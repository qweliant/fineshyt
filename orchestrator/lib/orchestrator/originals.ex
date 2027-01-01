defmodule Orchestrator.Originals do
  @moduledoc """
  Exports photos to a folder: the original files for editing and printing, or the
  library's smaller JPEGs for sharing.

  They go in a folder of their own, named after the project or collection. One export runs at a time, in the background, so leaving the page doesn't
  stop it. Files already in the folder are never overwritten: the same photo is
  skipped, which also lets a stopped export carry on, and a different one with
  the same name gets a number.
  """

  use GenServer

  alias Orchestrator.{Facet, Photos, Sidecars}
  alias Orchestrator.Collections.Export

  @topic "originals"
  # Copied under this name first, so a half-copied photo never looks finished.
  @partial "fineshyt-export.part"
  # Some memory card formats only keep every other second.
  @mtime_slack 2

  def start_link(opts), do: GenServer.start_link(__MODULE__, nil, name: opts[:name] || __MODULE__)

  def subscribe, do: Phoenix.PubSub.subscribe(Orchestrator.PubSub, @topic)

  @doc """
  The current or last export since the app opened, or `nil`:

    * `:name`, `:folder`, `:total`
    * `:copied`, `:already_there` — how many photos
    * `:missing` — names of photos whose original can't be found
    * `:failed` — `{name, reason}` for each that couldn't be copied
    * `:state` — `:running`, `:done`, `:stopped`, `:full` or `:crashed`
  """
  def status, do: GenServer.call(__MODULE__, :status)

  @doc """
  Start copying the photos that `scope` selects, which is as in
  `Photos.list_for_export/1`, to a folder called `name` inside `folder`.

  Options:

    * `:export` — an `Orchestrator.Collections.Export`
    * `:sheet` — from `Orchestrator.Collections.Sheet.new/2`
  """
  def start(name, scope, folder, options \\ []) do
    export = options[:export] || Facet.cascade(Export, [])
    photos = photos(scope, export)
    target = target(folder, name)

    cond do
      Path.type(folder) != :absolute or not File.dir?(folder) -> {:error, :no_folder}
      photos == [] -> {:error, :no_photos}
      match?({:error, _}, File.mkdir_p(target)) -> {:error, :cant_write}
      true -> GenServer.call(__MODULE__, {:start, name, target, photos, options[:sheet]})
    end
  end

  @doc """
  Whether an export would find its files: `:total`, `:ready`, `:unknown` for
  photos that don't know where their original is, and `:away` for ones whose
  original isn't there now, such as on a drive that isn't plugged in.
  """
  def check(scope, export) do
    photos = photos(scope, export)

    states =
      Enum.frequencies_by(photos, fn
        %{source: nil} -> :unknown
        %{source: source} -> if File.regular?(source), do: :ready, else: :away
      end)

    Map.merge(%{total: length(photos), ready: 0, unknown: 0, away: 0}, states)
  end

  # What to copy, and what to call it.
  defp photos(scope, export) do
    photos =
      Photos.list_for_export(if export.stars == :four, do: [at_least: "4"] ++ scope, else: scope)

    digits = max(length(Integer.digits(length(photos))), 2)

    for {photo, n} <- Enum.with_index(photos, 1) do
      original = photo.source_path || photo.file_path || "unknown"

      {source, file} =
        case export.files do
          :originals -> {photo.source_path, Path.basename(original)}
          :jpegs -> {photo.file_path, Path.basename(original, Path.extname(original)) <> ".jpg"}
        end

      number = if export.numbered, do: String.pad_leading("#{n} ", digits + 1, "0"), else: ""
      %{id: photo.id, source: source, file: number <> file}
    end
  end

  @doc "The folder that `start/4` puts the photos in."
  def target(folder, name) do
    folder = Path.expand(folder)
    name = folder_name(name)
    # Choosing the same folder again to carry on shouldn't nest another.
    if Path.basename(folder) == name, do: folder, else: Path.join(folder, name)
  end

  # Something every computer and drive accepts as a folder name.
  defp folder_name(name) do
    name =
      name
      |> String.replace(~r/[<>:"\/\\|?*\x00-\x1f]+/u, " ")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()
      |> String.trim_trailing(".")
      |> String.trim()

    cond do
      name == "" -> "Photos"
      name =~ ~r/^(con|prn|aux|nul|com\d|lpt\d)(\..*)?$/i -> name <> "_"
      true -> name
    end
  end

  @doc "Show the exported folder in Finder or Explorer."
  def open_folder do
    case status() do
      %{folder: folder} -> Orchestrator.ProblemReport.open_path(folder)
      _ -> :error
    end
  end

  def stop, do: GenServer.call(__MODULE__, :stop)

  @doc "Forget the last export, if it has finished."
  def dismiss, do: GenServer.call(__MODULE__, :dismiss)

  @impl GenServer
  def init(_), do: {:ok, %{export: nil, task: nil}}

  @impl GenServer
  def handle_call(:status, _from, state), do: {:reply, state.export, state}

  def handle_call({:start, _, _, _, _}, _from, %{task: %Task{}} = state),
    do: {:reply, {:error, :busy}, state}

  def handle_call({:start, name, folder, photos, sheet}, _from, state) do
    export = %{
      name: name,
      folder: folder,
      total: length(photos),
      copied: 0,
      already_there: 0,
      missing: [],
      failed: [],
      state: :running
    }

    server = self()

    task =
      Task.Supervisor.async_nolink(Orchestrator.TaskSupervisor, fn ->
        copy_all(photos, folder, sheet, &send(server, {:copied, &1, &2}))
      end)

    {:reply, :ok, update(%{state | task: task}, export)}
  end

  def handle_call(:stop, _from, %{task: %Task{} = task} = state) do
    Task.shutdown(task, :brutal_kill)
    {:reply, :ok, finish(state, :stopped)}
  end

  def handle_call(:stop, _from, state), do: {:reply, :ok, state}

  def handle_call(:dismiss, _from, %{task: nil} = state), do: {:reply, :ok, update(state, nil)}
  def handle_call(:dismiss, _from, state), do: {:reply, :ok, state}

  @impl GenServer
  def handle_info({:copied, name, result}, %{export: export} = state) do
    export =
      case result do
        :copied -> Map.update!(export, :copied, &(&1 + 1))
        :already_there -> Map.update!(export, :already_there, &(&1 + 1))
        :missing -> Map.update!(export, :missing, &(&1 ++ [name]))
        {:error, reason} -> Map.update!(export, :failed, &(&1 ++ [{name, reason}]))
      end

    {:noreply, update(state, export)}
  end

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, result)}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{task: %Task{ref: ref}} = state),
    do: {:noreply, finish(state, :crashed)}

  def handle_info(_, state), do: {:noreply, state}

  defp finish(state, result) do
    File.rm(Path.join(state.export.folder, @partial))
    update(%{state | task: nil}, %{state.export | state: result})
  end

  defp update(state, export) do
    Phoenix.PubSub.broadcast(Orchestrator.PubSub, @topic, {:originals, export})
    %{state | export: export}
  end

  # ── copying ───────────────────────────────────────────────────────────────

  defp copy_all(photos, folder, sheet, report) do
    {state, files} =
      Enum.reduce_while(photos, {:done, %{}}, fn photo, {_, files} ->
        case copy_photo(photo.source, Path.join(folder, photo.file)) do
          {:error, :enospc} ->
            {:halt, {:full, files}}

          {result, target} when result in [:copied, :already_there] ->
            report.(photo.file, result)
            {:cont, {:done, Map.put(files, photo.id, Path.basename(target))}}

          problem ->
            report.(photo.file, problem)
            {:cont, {:done, files}}
        end
      end)

    with {name, build} <- sheet, true <- files != %{} do
      case write_sheet(Path.join(folder, name), build.(files)) do
        :ok -> state
        {:error, :enospc} -> :full
        {:error, reason} -> report.(name, {:error, reason}) && state
      end
    else
      _ -> state
    end
  end

  # Like the photos: an earlier one may have been written on, so it stays.
  defp write_sheet(path, text, n \\ 1) do
    target = numbered(path, n)

    case File.read(target) do
      {:ok, ^text} -> :ok
      {:error, :enoent} -> File.write(target, text, [:exclusive])
      _ -> write_sheet(path, text, n + 1)
    end
  end

  defp copy_photo(nil, _target), do: :missing

  defp copy_photo(source, target) do
    case File.stat(source, time: :posix) do
      {:ok, %{type: :regular} = stat} ->
        {result, target} = free_name(target, stat)

        with :ok <- if(result == :new, do: copy(source, target, stat), else: :ok),
             :ok <- copy_sidecar(source, target),
             do: {if(result == :new, do: :copied, else: :already_there), target}

      {:error, reason} when reason not in [:enoent, :enotdir] ->
        {:error, reason}

      _ ->
        :missing
    end
  end

  # Edits made outside Fineshyt. One that's already there may hold newer ones.
  defp copy_sidecar(source, target) do
    sidecar = Sidecars.path_for(source)
    target = Sidecars.path_for(target)

    case File.stat(sidecar, time: :posix) do
      {:ok, %{type: :regular} = stat} ->
        if File.exists?(target), do: :ok, else: copy(sidecar, target, stat)

      _ ->
        :ok
    end
  end

  # `photo.tif`, or `photo (2).tif` if that's a different photo, and so on.
  defp free_name(path, stat, n \\ 1) do
    target = numbered(path, n)

    case File.stat(target, time: :posix) do
      {:error, _} ->
        {:new, target}

      {:ok, there} ->
        same? = there.size == stat.size and abs(there.mtime - stat.mtime) <= @mtime_slack
        if same?, do: {:already_there, target}, else: free_name(path, stat, n + 1)
    end
  end

  defp numbered(path, 1), do: path
  defp numbered(path, n), do: "#{Path.rootname(path)} (#{n})#{Path.extname(path)}"

  # Not `File.cp/2`: it would copy "read-only" too, and these are for editing.
  defp copy(source, target, stat) do
    partial = Path.join(Path.dirname(target), @partial)

    with {:ok, size} when size == stat.size <- File.copy(source, partial),
         :ok <- File.touch(partial, stat.mtime) do
      File.rename(partial, target)
    else
      {:ok, _} -> {:error, :incomplete}
      error -> error
    end
  end
end
