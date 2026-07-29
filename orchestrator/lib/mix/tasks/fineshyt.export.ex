defmodule Mix.Tasks.Fineshyt.Export do
  @shortdoc "Export a curated collection as WebP derivatives + manifest.json"

  @moduledoc """
  Writes a `fineshyt.export/v1` staging directory for the blog bridge.

  The contract lives in the blog repo at `docs/fineshyt-bridge.md`. In short:
  fineshyt writes web-ready WebP derivatives plus one `manifest.json` into a
  neutral staging directory; the blog pulls from a path passed on its own
  command line. Neither app knows where the other lives, and **originals
  never cross the boundary**.

  ## Run

      mix fineshyt.export --collection flowers
      mix fineshyt.export --collection flowers --min-rating 4
      mix fineshyt.export --collection flowers --out /tmp/staging

  Options:

    * `--collection` (required) — matched against the `project` column by
      slug, so `flowers` finds a project stored as `"Flowers"`.
    * `--out` — staging root. Defaults to `~/Exports/fineshyt/<collection>/`.
    * `--min-rating` — drop photos rated below N (unrated photos drop too).

  Only `curation_status = "complete"` rows are considered. `pending`,
  `failed` and `rejected` are never exported — `rejected` in particular is a
  soft-delete, so exporting it would undo a deletion on a public site.

  ## Exit status

  Non-zero if any photo failed, per §6. The manifest is still written with
  the photos that succeeded — §5 says the exporter "fails that photo", not
  the whole batch — so a run with one bad row gives you 92 usable photos
  *and* a red exit code, rather than making you choose.

  The dominant failure is a missing `subject`: that field is the sole source
  of `alt` text, and emitting a filename or an empty string in its place is
  an accessibility regression nobody notices until a screen reader hits it.

  ## Requires

  `cwebp` on `PATH` (`brew install webp`), or `CWEBP_BIN` pointing at it.
  Nothing else — no ai_worker, no llama-server.
  """

  use Mix.Task

  alias Orchestrator.Export

  @impl Mix.Task
  def run(args) do
    {opts, _, invalid} =
      OptionParser.parse(args,
        strict: [collection: :string, out: :string, min_rating: :integer]
      )

    unless invalid == [] do
      Mix.raise("Unrecognised option(s): #{inspect(Enum.map(invalid, &elem(&1, 0)))}")
    end

    collection =
      opts[:collection] ||
        Mix.raise("Pass --collection <name>, e.g.: mix fineshyt.export --collection flowers")

    Mix.Task.run("app.start")

    case Export.run(collection, out: opts[:out], min_rating: opts[:min_rating]) do
      {:ok, report} -> report_and_exit(report)
      {:error, reason} -> Mix.raise(describe(reason))
    end
  end

  defp report_and_exit(report) do
    Mix.shell().info("""
    collection : #{report.collection}  (project #{inspect(report.project)})
    staging    : #{report.out}
    manifest   : #{report.manifest_path}
    exported   : #{report.exported}/#{report.considered} photo(s)
    """)

    Enum.each(report.warnings, fn warning -> Mix.shell().info("  warn: " <> describe(warning)) end)

    case report.failures do
      [] ->
        :ok

      failures ->
        Mix.shell().error("\n#{length(failures)} photo(s) failed:")

        Enum.each(failures, fn {photo, reason} ->
          Mix.shell().error(
            "  id=#{photo.id} #{Path.basename(photo.file_path || "?")}: #{describe(reason)}"
          )
        end)

        # Deliberately not Mix.raise: the manifest on disk is valid and
        # usable, so this is "finished with errors", not "blew up".
        exit({:shutdown, 1})
    end
  end

  defp describe(:missing_alt),
    do: "no `subject` — alt text is required (§5); set a subject in the curator and re-run"

  defp describe(:no_file_path), do: "row has no file_path"
  defp describe({:source_missing, path}), do: "source file missing: #{path}"
  defp describe({:hash_failed, msg}), do: "could not hash source: #{msg}"
  defp describe({:cwebp_failed, code, out}), do: "cwebp exited #{code}: #{out}"
  defp describe(:empty_output), do: "cwebp produced a zero-byte file"
  defp describe(:unrecognized_format), do: "not a JPEG/PNG/WebP — cwebp cannot read it"

  defp describe(:cwebp_not_found),
    do: "cwebp not found. Install it (`brew install webp`) or set CWEBP_BIN=/path/to/cwebp"

  defp describe({:cwebp_bad_env, path}),
    do: "CWEBP_BIN points at #{path}, which does not exist"

  defp describe({:no_rows, project}),
    do: "no photos with curation_status=\"complete\" in project #{inspect(project)}"

  defp describe({:no_such_collection, name, projects}),
    do: "no project matches #{inspect(name)}. Known projects: #{inspect(projects)}"

  defp describe({:ambiguous_collection, name, projects}),
    do: "#{inspect(name)} matches more than one project: #{inspect(projects)}"

  defp describe({:stale_file, rel}),
    do: "#{rel} is in the staging dir but not in this manifest (left in place)"

  defp describe({:orientation_not_baked, rel, n}),
    do:
      "#{rel} source has EXIF Orientation=#{n}; cwebp cannot rotate pixels, " <>
        "so the derivative may display rotated"

  defp describe(other), do: inspect(other)
end
