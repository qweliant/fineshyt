defmodule Orchestrator.OriginalsFinder do
  @moduledoc """
  Finds the original files of photos that don't know where theirs is: imported
  before Fineshyt kept track, or moved since.

  Looks through a folder for files with the same name. When the photo's date is
  known, the file's has to agree, since cameras start their numbers over. If
  several files could be the one and nothing tells them apart, the photo is
  left alone and counted as unsure. Only reads from the folder.

  Also reads the size and type of originals whose place is known but that were
  imported before those were kept.
  """

  use GenServer

  import Ecto.Query, only: [from: 2]

  alias Orchestrator.{AiWorker, Photos, RawPreview, Repo}
  alias Orchestrator.Photos.{Original, Photo}

  @topic "originals_finder"
  # Most like the original first. A JPEG is often a copy of one of the others.
  @extensions ~w(.tif .tiff .psd) ++ RawPreview.raw_exts() ++ ~w(.png .webp .bmp .tga .jpg .jpeg)
  @rank @extensions |> Enum.with_index() |> Map.new()

  def start_link(opts), do: GenServer.start_link(__MODULE__, nil, name: opts[:name] || __MODULE__)

  def subscribe, do: Phoenix.PubSub.subscribe(Orchestrator.PubSub, @topic)

  @doc """
  The current or last search since the app opened, or `nil`: `:folder`,
  `:total`, `:found`, `:unsure`, `:not_found`, and `:state`, which is
  `:looking`, `:matching`, `:done`, `:stopped`, `:not_ready` or `:crashed`.
  """
  def status, do: GenServer.call(__MODULE__, :status)

  def start(folder) do
    if Path.type(folder) == :absolute and File.dir?(folder),
      do: GenServer.call(__MODULE__, {:start, Path.expand(folder)}),
      else: {:error, :no_folder}
  end

  def stop, do: GenServer.call(__MODULE__, :stop)
  def dismiss, do: GenServer.call(__MODULE__, :dismiss)

  @impl GenServer
  def init(_), do: {:ok, %{search: nil, task: nil}}

  @impl GenServer
  def handle_call(:status, _from, state), do: {:reply, state.search, state}

  def handle_call({:start, _}, _from, %{task: %Task{}} = state),
    do: {:reply, {:error, :busy}, state}

  def handle_call({:start, folder}, _from, state) do
    server = self()
    search = %{folder: folder, total: 0, found: 0, unsure: 0, not_found: 0, state: :looking}

    task =
      Task.Supervisor.async_nolink(Orchestrator.TaskSupervisor, fn ->
        run(folder, &send(server, {:update, &1}))
      end)

    {:reply, :ok, update(%{state | task: task}, search)}
  end

  def handle_call(:stop, _from, %{task: %Task{} = task} = state) do
    Task.shutdown(task, :brutal_kill)
    {:reply, :ok, update(%{state | task: nil}, %{state.search | state: :stopped})}
  end

  def handle_call(:stop, _from, state), do: {:reply, :ok, state}

  def handle_call(:dismiss, _from, %{task: nil} = state), do: {:reply, :ok, update(state, nil)}
  def handle_call(:dismiss, _from, state), do: {:reply, :ok, state}

  @impl GenServer
  def handle_info({:update, changes}, %{search: %{}} = state),
    do: {:noreply, update(state, Map.merge(state.search, changes))}

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, update(%{state | task: nil}, %{state.search | state: result})}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{task: %Task{ref: ref}} = state),
    do: {:noreply, update(%{state | task: nil}, %{state.search | state: :crashed})}

  def handle_info(_, state), do: {:noreply, state}

  defp update(state, search) do
    Phoenix.PubSub.broadcast(Orchestrator.PubSub, @topic, {:originals_finder, search})
    %{state | search: search}
  end

  # ── searching ─────────────────────────────────────────────────────────────

  defp run(folder, report) do
    {known, photos} =
      Repo.all(
        from p in Photo,
          where: p.curation_status in ^Photos.usable_statuses(),
          select: struct(p, [:id, :file_path, :source_path, :captured_at, :original])
      )
      |> Enum.split_with(&(&1.source_path && File.regular?(&1.source_path)))

    report.(%{total: length(photos)})
    files = index(folder)
    report.(%{state: :matching})
    counts = %{found: 0, unsure: 0, not_found: 0}

    photos
    |> Task.async_stream(&{&1, find(&1, files)}, max_concurrency: 4, timeout: :infinity)
    |> Enum.reduce_while(counts, fn
      {:ok, {_, :not_ready}}, _ ->
        {:halt, :not_ready}

      {:ok, {photo, result}}, counts ->
        key = save(photo, result)
        counts = Map.update!(counts, key, &(&1 + 1))
        # Often enough to watch, without redrawing for each of thousands.
        if rem(Enum.sum(Map.values(counts)), 25) == 0, do: report.(counts)
        {:cont, counts}
    end)
    |> case do
      :not_ready ->
        :not_ready

      counts ->
        report.(counts)
        describe(known)
        :done
    end
  end

  defp describe(photos) do
    photos
    |> Enum.filter(&is_nil(&1.original))
    |> Task.async_stream(&{&1.id, Original.read(&1.source_path)},
      max_concurrency: 4,
      timeout: :infinity
    )
    |> Enum.each(fn {:ok, {id, original}} -> original && Photos.set_original(id, original) end)
  end

  defp save(photo, {:found, path}) do
    Repo.update_all(from(p in Photo, where: p.id == ^photo.id),
      set: [source_path: path, original: Original.read(path)]
    )

    :found
  end

  defp save(_photo, result), do: result

  defp find(photo, files) do
    name = photo.source_path || photo.file_path || ""
    stem = stem(name)

    case files[stem] do
      nil ->
        # Fineshyt called the second DSC_0001 it imported DSC_0001_1.
        with [_, shorter] <- Regex.run(~r/^(.+)_\d{1,2}$/, stem),
             [_ | _] = paths <- files[shorter] do
          choose(paths, photo, _renamed = true)
        else
          _ -> :not_found
        end

      paths ->
        choose(paths, photo, false)
    end
  end

  defp choose(paths, %{captured_at: nil}, renamed?) do
    if renamed? or not same_photo?(paths), do: :unsure, else: {:found, best(paths)}
  end

  defp choose(paths, %{captured_at: captured_at}, renamed?) do
    dates = Enum.map(paths, &{&1, date(&1)})

    agree =
      for {path, {:ok, %NaiveDateTime{} = date}} <- dates, same_time?(date, captured_at), do: path

    undated = for {path, {:ok, nil}} <- dates, do: path

    cond do
      Enum.any?(dates, &match?({_, :not_ready}, &1)) -> :not_ready
      agree != [] -> {:found, best(agree)}
      undated != [] and not renamed? and same_photo?(undated) -> {:found, best(undated)}
      undated != [] -> :unsure
      Enum.any?(dates, &match?({_, :error}, &1)) -> :unsure
      true -> :not_found
    end
  end

  # One file, one folder's RAW and TIFF of the same shot, or exact copies.
  defp same_photo?([_]), do: true

  defp same_photo?(paths) do
    one_folder? = paths |> Enum.uniq_by(&Path.dirname/1) |> length() == 1

    sizes =
      Enum.map(paths, fn path ->
        case File.stat(path) do
          {:ok, stat} -> stat.size
          _ -> path
        end
      end)

    one_folder? or sizes |> Enum.uniq() |> length() == 1
  end

  defp best(paths), do: Enum.min_by(paths, &{@rank[extension(&1)], length(Path.split(&1)), &1})

  defp same_time?(a, b), do: abs(NaiveDateTime.diff(a, b)) <= 1

  defp date(path) do
    response =
      Req.post(AiWorker.url("/api/v1/exif"), json: %{file_path: path}, receive_timeout: 30_000)

    with false <- AiWorker.down?(response),
         {:ok, %{status: 200, body: %{"captured_at" => text}}} <- response do
      case NaiveDateTime.from_iso8601(text || "") do
        {:ok, date} -> {:ok, date}
        _ -> {:ok, nil}
      end
    else
      true -> :not_ready
      _ -> :error
    end
  end

  # Every photo file under `folder` by its name, whatever its capitals. Not
  # `Path.wildcard/1`, which gives brackets in folder names a meaning.
  defp index(folder) do
    uploads = Path.expand(Orchestrator.Uploads.dir())

    [folder]
    |> files(uploads, [])
    # A copy that was cut short can leave an empty file behind.
    |> Enum.reject(&match?({:ok, %{size: 0}}, File.stat(&1)))
    |> Enum.group_by(&stem/1)
  end

  defp files([], _skip, found), do: found
  defp files([skip | rest], skip, found), do: files(rest, skip, found)

  defp files([path | rest], skip, found) do
    case File.ls(path) do
      {:ok, names} ->
        # Dot files include the ones Macs leave next to photos on drives.
        {photos, others} =
          names
          |> Enum.reject(&String.starts_with?(&1, [".", "$"]))
          |> Enum.map(&Path.join(path, &1))
          |> Enum.split_with(&Map.has_key?(@rank, extension(&1)))

        # Not through links, which can lead back here.
        folders = Enum.filter(others, &match?({:ok, %{type: :directory}}, File.lstat(&1)))
        files(folders ++ rest, skip, photos ++ found)

      _ ->
        files(rest, skip, found)
    end
  end

  defp extension(path), do: path |> Path.extname() |> String.downcase()

  # Macs spell accents differently from everyone else.
  defp stem(path) do
    path |> Path.basename() |> Path.rootname() |> String.normalize(:nfc) |> String.downcase()
  end
end
