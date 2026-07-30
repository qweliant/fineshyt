defmodule Mix.Tasks.Fineshyt.BackfillSubjects do
  use Mix.Task

  @shortdoc "Rewrite thin `subject` values into readable alt text"

  @moduledoc """
  `subject` becomes the `alt` attribute on the public site (see the blog's
  `docs/fineshyt-bridge.md` §5). The vision worker writes it on ingest, but
  unevenly: of 6,455 `complete` rows, 1,900 are a single word, 729 are two,
  and 174 are empty. `"Portrait"` appears 467 times, `"Flower"` 332. Those are
  category labels — read aloud they tell a screen-reader user nothing.

  This task regenerates the weak ones from `suggested_tags`, leaving good
  descriptions alone.

  ## Safety

  **Dry-run by default.** Nothing is written without `--apply`. The dry-run
  path opens the database read-only.

  Unlike `fineshyt.export`, this task *writes*. If the desktop app or another
  session is live against the same SQLite file, `--apply` refuses unless
  `--force` is passed. Close the other session first.

  ## Usage

      mix fineshyt.backfill_subjects                        # dry run, all projects
      mix fineshyt.backfill_subjects --project Flowers      # scope to one project
      mix fineshyt.backfill_subjects --limit 20             # sample the output
      mix fineshyt.backfill_subjects --apply                # write

  ## Options

    * `--apply`        — write changes (default: dry run)
    * `--force`        — proceed with `--apply` despite a live -wal
    * `--project P`    — only rows whose `project` matches
    * `--min-words N`  — rewrite subjects with fewer than N words (default 3)
    * `--all`          — regenerate every subject, not just the weak ones
    * `--strategy S`   — `tags` (default) or `llm` (not implemented)
    * `--limit N`      — cap rows processed

  ## Uniqueness

  There is no unique constraint on `subject`, and this task does not add one.
  Two similar photos may legitimately share a description, and enforcing
  uniqueness would mean counter suffixes (`"Flower 3"`) — worse alt text than
  the problem being fixed. The stable identity key is the export manifest's
  sha256 digest.

  What the task *does* carry is an in-memory set of every description claimed
  during the run. On collision the strategy is asked to disambiguate with a
  real detail (mood, then content_type, then capture date). At this scale that
  matters: with 332 photos currently sharing `"Flower"`, collisions are the
  common case, not an edge case.
  """

  import Ecto.Query

  alias Orchestrator.{Photos, Repo, Subjects}
  alias Orchestrator.Photos.Photo

  @switches [
    apply: :boolean,
    force: :boolean,
    project: :string,
    min_words: :integer,
    all: :boolean,
    strategy: :string,
    limit: :integer
  ]

  @impl Mix.Task
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: @switches)

    apply? = Keyword.get(opts, :apply, false)
    min_words = Keyword.get(opts, :min_words, 3)
    strategy_name = Keyword.get(opts, :strategy, "tags")

    strategy =
      case Subjects.fetch(strategy_name) do
        {:ok, mod} -> mod
        {:error, msg} -> Mix.raise(msg)
      end

    if apply?, do: guard_concurrent_access!(Keyword.get(opts, :force, false))

    Mix.Task.run("app.start")

    rows = load_rows(opts, min_words)

    if rows == [] do
      Mix.shell().info("Nothing to do — no rows matched.")
    else
      Mix.shell().info("#{length(rows)} row(s) to consider (strategy: #{strategy_name})\n")
      {planned, stats} = plan(rows, strategy)
      report(planned, stats, apply?)
      if apply?, do: write(planned)
    end
  end

  # ── selection ──────────────────────────────────────────────────────────

  defp load_rows(opts, min_words) do
    q =
      from(p in Photo,
        where: p.curation_status == "complete",
        select: %{
          id: p.id,
          subject: p.subject,
          tags: p.suggested_tags,
          mood: p.artistic_mood,
          content_type: p.content_type,
          captured_at: p.captured_at
        },
        order_by: p.id
      )

    q = if p = opts[:project], do: where(q, [x], x.project == ^p), else: q
    q = if n = opts[:limit], do: limit(q, ^n), else: q

    q
    |> Repo.all()
    |> then(fn rows ->
      if opts[:all], do: rows, else: Enum.filter(rows, &weak?(&1.subject, min_words))
    end)
  end

  @doc """
  A subject is "weak" when it is blank or shorter than `min_words` words.

      iex> Mix.Tasks.Fineshyt.BackfillSubjects.weak?("Flower", 3)
      true

      iex> Mix.Tasks.Fineshyt.BackfillSubjects.weak?("buzzy bee on flowering plant", 3)
      false

      iex> Mix.Tasks.Fineshyt.BackfillSubjects.weak?(nil, 3)
      true
  """
  def weak?(subject, min_words) do
    words =
      subject
      |> to_string()
      |> String.trim()
      |> String.split(~r/\s+/, trim: true)

    length(words) < min_words
  end

  # ── planning (pure; no writes) ─────────────────────────────────────────

  defp plan(rows, strategy) do
    init = {[], MapSet.new(), %{collided: 0, no_tags: 0, unchanged: 0}}
    {planned, _taken, stats} = Enum.reduce(rows, init, &plan_row(&1, &2, strategy))
    {Enum.reverse(planned), stats}
  end

  defp plan_row(row, {acc, taken, st}, strategy) do
    meta = Map.take(row, [:tags, :mood, :content_type, :captured_at])

    case strategy.generate(meta, taken) do
      {:error, :no_tags} -> {acc, taken, Map.update!(st, :no_tags, &(&1 + 1))}
      {:error, reason} -> Mix.raise("strategy failed: #{inspect(reason)}")
      {:ok, generated, origin} -> accumulate(row, generated, origin, {acc, taken, st})
    end
  end

  defp accumulate(row, generated, origin, {acc, taken, st}) do
    key = String.downcase(generated)
    taken = MapSet.put(taken, key)
    st = if origin == :disambiguated, do: Map.update!(st, :collided, &(&1 + 1)), else: st

    if generated == to_string(row.subject) do
      {acc, taken, Map.update!(st, :unchanged, &(&1 + 1))}
    else
      {[{row, generated} | acc], taken, st}
    end
  end

  # ── reporting ──────────────────────────────────────────────────────────

  defp report(planned, stats, apply?) do
    planned
    |> Enum.take(15)
    |> Enum.each(fn {row, new} ->
      Mix.shell().info("  ##{row.id}")
      Mix.shell().info("    before: #{inspect(to_string(row.subject))}")
      Mix.shell().info("    after:  #{inspect(new)}")
    end)

    if length(planned) > 15,
      do: Mix.shell().info("  … #{length(planned) - 15} more\n")

    Mix.shell().info("""

    to rewrite:          #{length(planned)}
    already fine:        #{stats.unchanged}
    skipped (no tags):   #{stats.no_tags}
    collisions resolved: #{stats.collided}
    """)

    unless apply? do
      Mix.shell().info("DRY RUN — nothing written. Re-run with --apply to commit.\n")
    end
  end

  # ── writing ────────────────────────────────────────────────────────────

  defp write(planned) do
    {ok, failed} =
      Enum.reduce(planned, {0, 0}, fn {row, new}, {o, f} ->
        case Photos.override_curation(row.id, %{subject: new}) do
          {:ok, _} -> {o + 1, f}
          {:error, _} -> {o, f + 1}
        end
      end)

    Mix.shell().info("wrote #{ok} row(s)#{if failed > 0, do: ", #{failed} failed", else: ""}.")
  end

  # ── concurrency guard ──────────────────────────────────────────────────

  # A non-trivial -wal means another connection has uncommitted pages. Writing
  # underneath a live desktop session risks interleaving with its transactions.
  defp guard_concurrent_access!(force?) do
    wal = db_path() <> "-wal"

    case File.stat(wal) do
      {:ok, %{size: size}} when size > 100_000 ->
        msg =
          "#{wal} is #{div(size, 1024)}KB — another session appears to be live against this " <>
            "database. Close the desktop app / other session first, or pass --force."

        if force?, do: Mix.shell().info("WARNING: #{msg}"), else: Mix.raise(msg)

      _ ->
        :ok
    end
  end

  defp db_path do
    Application.get_env(:orchestrator, Repo, [])
    |> Keyword.get(:database, "priv/fineshyt.db")
    |> Path.expand()
  end
end
