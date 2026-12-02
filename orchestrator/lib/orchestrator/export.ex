defmodule Orchestrator.Export do
  @moduledoc """
  Photo export for the fineshyt → blog bridge (`fineshyt.export/v1`).

  Implements the fineshyt half of `docs/fineshyt-bridge.md` (owned by the
  blog repo). That file is the contract; nothing here should be changed
  without changing it first.

  ## Shape of a staging directory

      <out>/
        manifest.json
        <collection>/dsc3453.webp
        <collection>/dsc3453.thumb.webp

  The nesting is redundant when `--out` already ends in the collection name
  (the default does), but it is what §2 of the spec draws and what §3 means
  by "`file` — path relative to the staging root, always
  `<collection>/<slug>.webp`". Keeping it means a staging root could hold
  more than one collection later without the layout changing.

  ## What is deliberately *not* here

  No incremental/skip-existing logic. §7 asks that re-running be safe, not
  that it be fast: every run re-encodes from scratch, so the output is a
  pure function of the database plus the source files. `id` is the sha256 of
  the source, so a re-encode produces the same `id` and the importer sees an
  update rather than a new photo.
  """

  import Ecto.Query

  alias Orchestrator.Export.Image
  alias Orchestrator.Export.Manifest
  alias Orchestrator.Export.Slug
  alias Orchestrator.Photos.Photo
  alias Orchestrator.Repo

  # §4. `@thumb_quality` has no home in the §3 `derivative` object, so it is
  # applied but not published — see Manifest.Derivative.
  @max_edge 2400
  @quality 80
  @thumb_max_edge 600
  @thumb_quality 75

  @doc "Default staging root: `~/Exports/fineshyt` (§2)."
  def default_root, do: Path.join([System.user_home!(), "Exports", "fineshyt"])

  @doc """
  Export one collection.

  `collection` is matched against the `project` column. Matching is by slug,
  so `--collection flowers` finds the project literally stored as
  `"Flowers"` — projects are free text typed by a human ("KFG ppl"), while
  §3 requires `collection` to be a slug, so the two cannot be the same
  string and something has to bridge them.

  ## Options

    * `:out` — staging root. Defaults to `default_root()/<collection-slug>`.
    * `:min_rating` — drop photos whose `user_rating` is below this (or nil).

  ## Returns

  `{:ok, report}` where `report` carries `:manifest_path`, `:exported`,
  `:failures` and `:warnings`. A non-empty `:failures` list still yields
  `{:ok, _}` with a manifest containing the photos that did succeed — §5
  says the exporter "fails that photo", not the batch — and it is the
  caller's job to turn that into a non-zero exit status per §6.

  `{:error, reason}` is returned only when nothing could be exported at all.
  """
  @spec run(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(collection, opts \\ []) do
    slug = Slug.slugify(collection)

    with {:ok, cwebp} <- Image.cwebp_path(),
         {:ok, project} <- resolve_project(collection),
         rows = list_for_export(project, opts[:min_rating]),
         {:ok, rows} <- ensure_any(rows, project) do
      out = opts[:out] || Path.join(default_root(), slug)
      File.mkdir_p!(Path.join(out, slug))

      {entries, failures, warnings} = build_entries(rows, cwebp, out, slug)

      manifest = %Manifest{
        collection: slug,
        exported_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
        source: %Manifest.Source{preference_model_version: model_version(rows)},
        derivative: %Manifest.Derivative{
          max_edge: @max_edge,
          quality: @quality,
          thumb_max_edge: @thumb_max_edge
        },
        photos: entries
      }

      manifest_path = Path.join(out, "manifest.json")
      File.write!(manifest_path, Jason.encode!(manifest, pretty: true) <> "\n")

      {:ok,
       %{
         project: project,
         collection: slug,
         out: out,
         manifest_path: manifest_path,
         exported: length(entries),
         considered: length(rows),
         failures: failures,
         warnings: warnings ++ stale_warnings(out, slug, entries)
       }}
    end
  end

  @doc """
  Rows eligible for export (§3 "export filter", §6 "row selection").

  `curation_status == "complete"` only — `pending` is unfinished, `failed`
  is broken, and `rejected` is a soft-delete that must never resurface on a
  public site.

  Ordering is chronological with undated photos last, tie-broken by `id`.
  It is a total order, which matters: slug collision suffixes (`-2`) are
  assigned in iteration order, so a stable sort is what keeps filenames
  stable across re-exports.
  """
  @spec list_for_export(String.t(), integer() | nil) :: [struct()]
  def list_for_export(project, min_rating \\ nil) do
    Photo
    |> where([p], p.curation_status == "complete")
    |> where([p], p.project == ^project)
    |> then(fn q ->
      if min_rating,
        do: where(q, [p], not is_nil(p.user_rating) and p.user_rating >= ^min_rating),
        else: q
    end)
    |> Repo.all()
    |> Enum.sort_by(fn p -> {is_nil(p.captured_at), p.captured_at, p.id} end)
  end

  @doc """
  Map a free-text `project` value onto the requested collection.

  Exact match first; otherwise the unique project whose slug matches. An
  ambiguous slug (two projects slugging the same) is an error rather than a
  silent pick.
  """
  @spec resolve_project(String.t()) :: {:ok, String.t()} | {:error, term()}
  def resolve_project(collection) do
    projects =
      Repo.all(
        from p in Photo,
          where: not is_nil(p.project) and p.project != "",
          select: p.project,
          distinct: true
      )

    if collection in projects do
      {:ok, collection}
    else
      match_by_slug(projects, Slug.slugify(collection), collection)
    end
  end

  defp match_by_slug(projects, wanted, collection) do
    case Enum.filter(projects, &(Slug.slugify(&1) == wanted)) do
      [one] -> {:ok, one}
      [] -> {:error, {:no_such_collection, collection, Enum.sort(projects)}}
      many -> {:error, {:ambiguous_collection, collection, Enum.sort(many)}}
    end
  end

  defp ensure_any([], project), do: {:error, {:no_rows, project}}
  defp ensure_any(rows, _project), do: {:ok, rows}

  # --- entry construction ---------------------------------------------------

  defp build_entries(rows, cwebp, out, collection) do
    {entries, failures, warnings, _taken} =
      Enum.reduce(rows, {[], [], [], MapSet.new()}, fn row, {ok, bad, warn, taken} ->
        {slug, taken} = Slug.allocate(Slug.slugify(Path.basename(row.file_path)), taken)

        case build_entry(row, cwebp, out, collection, slug) do
          {:ok, entry, entry_warnings} ->
            {[entry | ok], bad, warn ++ entry_warnings, taken}

          {:error, reason} ->
            # The slug stays claimed even on failure so that a retry after
            # fixing one photo does not renumber its neighbours.
            {ok, [{row, reason} | bad], warn, taken}
        end
      end)

    {Enum.reverse(entries), Enum.reverse(failures), warnings}
  end

  defp build_entry(row, cwebp, out, collection, slug) do
    rel_file = Path.join(collection, "#{slug}.webp")
    rel_thumb = Path.join(collection, "#{slug}.thumb.webp")

    with {:ok, alt} <- alt_text(row),
         :ok <- source_readable(row.file_path),
         {:ok, digest} <- sha256(row.file_path),
         {:ok, main} <-
           Image.encode(cwebp, row.file_path, Path.join(out, rel_file), @max_edge, @quality),
         {:ok, _thumb} <-
           Image.encode(
             cwebp,
             row.file_path,
             Path.join(out, rel_thumb),
             @thumb_max_edge,
             @thumb_quality
           ) do
      entry = %Manifest.Entry{
        id: "sha256:" <> digest,
        file: rel_file,
        thumb: rel_thumb,
        width: main.width,
        height: main.height,
        bytes: main.bytes,
        alt: alt,
        taken_at: taken_at(row.captured_at),
        rating: row.user_rating,
        preference_score: row.preference_score,
        chefs_pick: row.manual_match == true,
        tags: row.suggested_tags || [],
        mood: blank_to_nil(row.artistic_mood),
        content_type: blank_to_nil(row.content_type)
      }

      {:ok, entry, orientation_warnings(row.file_path, rel_file)}
    end
  end

  # §5. `subject` is the only source of alt text. A filename or an empty
  # string is worse than a hard failure because the regression is invisible
  # until someone reaches it with a screen reader.
  #
  # The spec offers "subject → subject + content_type → hard error" as the
  # fallback chain. With `subject` blank, "subject + content_type" degrades
  # to bare `content_type` — a value like "abstract" or "still_life", which
  # is a category label, not a description, and would reintroduce exactly
  # the uselessness §5 exists to prevent. So the chain is collapsed: present
  # `subject`, or fail.
  defp alt_text(%Photo{subject: subject}) do
    case blank_to_nil(subject) do
      nil -> {:error, :missing_alt}
      text -> {:ok, text}
    end
  end

  defp source_readable(path) do
    cond do
      is_nil(path) -> {:error, :no_file_path}
      not File.exists?(path) -> {:error, {:source_missing, path}}
      true -> :ok
    end
  end

  # §3: the id hashes the *source*, not the derivative, so re-encoding at a
  # different quality is an update rather than a new photo (§7).
  defp sha256(path) do
    digest =
      path
      |> File.stream!(1_048_576)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    {:ok, digest}
  rescue
    e -> {:error, {:hash_failed, Exception.message(e)}}
  end

  # §4 asks to strip all metadata "except orientation". cwebp can strip but
  # cannot bake a rotation into the pixels, and WebP's own EXIF orientation
  # is unevenly honoured by browsers. So a non-identity orientation is
  # surfaced as a warning instead of being silently dropped, which would
  # publish a sideways photo.
  defp orientation_warnings(src, rel_file) do
    case Image.orientation(src) do
      {:ok, 1} -> []
      {:ok, n} -> [{:orientation_not_baked, rel_file, n}]
      {:error, _} -> []
    end
  end

  # §3 shows `taken_at` as a date ("2024-06-01") though `captured_at` is a
  # naive datetime. Truncating to the date drops the clock time, which the
  # blog only uses for chronological sort anyway.
  defp taken_at(nil), do: nil
  defp taken_at(%NaiveDateTime{} = dt), do: dt |> NaiveDateTime.to_date() |> Date.to_iso8601()

  # `preference_model_version` is per-row in fineshyt but batch-level in the
  # manifest. Real data mixes versions within one project (rows get rescored
  # incrementally), so the newest is reported; `warnings` does not carry
  # this because it is normal, not anomalous.
  defp model_version(rows) do
    rows
    |> Enum.map(& &1.preference_model_version)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      versions -> Enum.max(versions)
    end
  end

  # Files left behind by a previous export of a now-smaller collection. Not
  # deleted: the staging dir is the user's, and §7 puts orphan handling on
  # the import side behind an explicit `--prune`.
  defp stale_warnings(out, collection, entries) do
    expected =
      entries
      |> Enum.flat_map(&[&1.file, &1.thumb])
      |> MapSet.new()

    dir = Path.join(out, collection)

    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.map(&Path.join(collection, &1))
        |> Enum.reject(&MapSet.member?(expected, &1))
        |> Enum.map(&{:stale_file, &1})

      {:error, _} ->
        []
    end
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(str) when is_binary(str) do
    case String.trim(str) do
      "" -> nil
      trimmed -> trimmed
    end
  end
end
