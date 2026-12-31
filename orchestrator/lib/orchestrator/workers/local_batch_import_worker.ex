defmodule Orchestrator.Workers.LocalBatchImportWorker do
  use Oban.Worker,
    queue: :ai_jobs,
    max_attempts: 2

  require Logger

  alias Orchestrator.{Photos, RawPreview}

  # Formats Pillow can open natively in the ai_worker
  @pillow_exts ~w(.tif .tiff .jpg .jpeg .png .webp .bmp .tga .psd)
  @all_exts MapSet.new(@pillow_exts ++ RawPreview.raw_exts())

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"dir_path" => dir_path} = args
      }) do
    sample = Map.get(args, "sample")
    project = Map.get(args, "project")

    Logger.info("Starting local ingest from #{dir_path} (sample: #{inspect(sample)})...")

    # Expand so a hand-typed `~/Pictures` works.
    with {:ok, file_paths} <- scan_directory(Path.expand(dir_path)) do
      # Drop what's in the library before picking, so asking for 50 gets 50.
      # `normalize_stem/1` makes `IMG_001 copy.NEF` count as `IMG_001.jpg`, and
      # a RAW and JPEG with the same name count as one photo, for which the
      # JPEG is used: it's quicker and looks the way the camera showed it.
      stems = Enum.map(file_paths, &Photos.normalize_stem/1)
      already_done = Photos.existing_stems(stems)

      new_paths =
        file_paths
        |> Enum.sort_by(&preference/1)
        |> Enum.uniq_by(&Photos.normalize_stem/1)
        |> Enum.reject(&MapSet.member?(already_done, Photos.normalize_stem(&1)))
        |> Enum.shuffle()

      picked =
        if is_integer(sample) and sample > 0, do: Enum.take(new_paths, sample), else: new_paths

      Logger.info(
        "Found #{length(file_paths)} files, #{length(new_paths)} new; importing #{length(picked)}."
      )

      for file_path <- picked do
        ref = make_ref() |> inspect()

        %{
          "file_path" => file_path,
          "ref" => ref,
          "source" => "local",
          "project" => project
        }
        |> Orchestrator.Workers.ConversionWorker.new()
        |> Oban.insert()
      end

      Photos.broadcast({:import_started, length(picked), length(new_paths) - length(picked)})

      :ok
    else
      {:error, detail} ->
        Logger.error("Local ingest failed: #{detail}")
        Phoenix.PubSub.broadcast(Orchestrator.PubSub, "photo_updates", {:import_failed, detail})
        # The folder won't fix itself, so don't retry.
        {:cancel, detail}
    end
  end

  defp preference(path) do
    cond do
      String.downcase(Path.extname(path)) in ~w(.jpg .jpeg) -> 0
      RawPreview.raw?(path) -> 2
      true -> 1
    end
  end

  defp scan_directory(dir_path) do
    cond do
      not File.dir?(dir_path) ->
        {:error, "Directory not found: #{dir_path}"}

      true ->
        files = walk(dir_path)

        if files == [] do
          {:error, "No supported image files found in #{dir_path}"}
        else
          {:ok, files}
        end
    end
  end

  defp walk(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.flat_map(entries, fn entry ->
          # Skip dotfiles (incl. macOS ._sidecar resource forks)
          if String.starts_with?(entry, ".") do
            []
          else
            path = Path.join(dir, entry)

            # An empty file is what an interrupted copy leaves behind.
            case File.stat(path) do
              {:ok, %{type: :directory}} ->
                walk(path)

              {:ok, %{type: :regular, size: size}} when size > 0 ->
                if supported?(path), do: [path], else: []

              _ ->
                []
            end
          end
        end)

      {:error, _} ->
        []
    end
  end

  defp supported?(path) do
    MapSet.member?(@all_exts, path |> Path.extname() |> String.downcase())
  end
end
