defmodule OrchestratorWeb.CuratorLive do
  use OrchestratorWeb, :live_view

  import Ecto.Query, only: [from: 2]

  alias Orchestrator.{FolderPicker, ImportStatus, Photos, Repo}
  alias Orchestrator.Workers.LocalBatchImportWorker

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Orchestrator.PubSub, "photo_updates")

    # Backfill log from photos curated in the last 30 minutes
    cutoff = DateTime.utc_now() |> DateTime.add(-30 * 60, :second)

    recent =
      Repo.all(
        from p in Orchestrator.Photos.Photo,
          where: p.inserted_at >= ^cutoff and p.curation_status == "complete",
          order_by: [desc: p.inserted_at],
          limit: 100,
          select: %{
            file_path: p.file_path,
            subject: p.subject,
            content_type: p.content_type
          }
      )

    activity_log =
      Enum.map(recent, fn r ->
        %{
          filename: if(r.file_path, do: Path.basename(r.file_path), else: ""),
          subject: r.subject || "—",
          content_type: r.content_type || "—"
        }
      end)

    socket =
      socket
      |> assign(:status, :idle)
      |> assign(:tick, nil)
      |> assign(:dir_path, "")
      |> assign(:can_browse, FolderPicker.available?())
      |> assign(:suggested_paths, FolderPicker.suggestions())
      |> assign(:sample, 50)
      |> assign(:project, "")
      |> assign(:total, 0)
      |> assign(:unreadable, 0)
      |> assign(:more, 0)
      |> assign(:undescribed, 0)
      |> assign(:import_error, nil)
      |> assign(:activity_log, activity_log)
      |> refresh()

    {:ok, socket}
  end

  @impl Phoenix.LiveView
  def handle_event("set_path", %{"dir_path" => path}, socket) do
    {:noreply, assign(socket, dir_path: path)}
  end

  @impl Phoenix.LiveView
  def handle_event("browse_directory", _params, socket) do
    case FolderPicker.pick("Select a folder to import") do
      {:ok, path} ->
        {:noreply, assign(socket, dir_path: path, import_error: nil)}

      :cancelled ->
        {:noreply, socket}

      :unavailable ->
        {:noreply,
         assign(socket, import_error: "No folder dialog on this system. Paste a path instead.")}
    end
  end

  @impl Phoenix.LiveView
  def handle_event("ingest", params, socket) do
    dir_path = params |> Map.get("dir_path", "") |> String.trim()
    project = params |> Map.get("project", "") |> String.trim()

    sample =
      case Integer.parse(Map.get(params, "sample", "50")) do
        {n, _} when n > 0 -> n
        _ -> 50
      end

    if dir_path != "" do
      %{"dir_path" => dir_path, "sample" => sample, "project" => project}
      |> LocalBatchImportWorker.new()
      |> Oban.insert()
    end

    {:noreply,
     socket
     |> assign(
       status: :idle,
       dir_path: dir_path,
       project: project,
       import_error: nil,
       total: 0,
       unreadable: 0,
       more: 0,
       undescribed: 0,
       activity_log: []
     )
     |> refresh()}
  end

  @impl Phoenix.LiveView
  def handle_event("stop", _params, socket) do
    # Pause both pipeline queues so executing workers can't sneak a follow-on
    # job in (ConversionWorker enqueues ai_jobs; LocalBatchImportWorker
    # enqueues conversion). Then cancel everything in flight, sweep stragglers
    # after a brief delay, and resume so the next ingest works.
    Oban.pause_queue(queue: :conversion)
    Oban.pause_queue(queue: :ai_jobs)

    Oban.cancel_all_jobs(from(j in Oban.Job, where: j.queue in ["ai_jobs", "conversion"]))

    Process.send_after(self(), :stop_sweep, 250)

    {:noreply, socket |> assign(status: :idle, total: 0) |> cancel_tick()}
  end

  @impl Phoenix.LiveView
  def handle_event("clear_log", _params, socket) do
    {:noreply, assign(socket, activity_log: [])}
  end

  @impl Phoenix.LiveView
  def handle_info(:tick, socket), do: {:noreply, refresh(socket)}

  # `more` is how many new photos the folder has beyond the ones picked.
  def handle_info({:import_started, count, more}, socket) do
    {:noreply, socket |> assign(status: :ingesting, total: count, more: more) |> refresh()}
  end

  def handle_info({:import_failed, reason}, socket) do
    {:noreply, socket |> assign(status: :idle, import_error: reason) |> cancel_tick()}
  end

  def handle_info({:curation_complete, _ref, metadata, basename}, socket) do
    entry = %{
      filename: basename,
      subject: metadata["subject"] || "—",
      content_type: metadata["content_type"] || "—"
    }

    {:noreply, socket |> log(entry) |> refresh()}
  end

  def handle_info({:conversion_failed, _ref, basename, reason}, socket) do
    {:noreply, socket |> update(:unreadable, &(&1 + 1)) |> log_failure(basename, reason)}
  end

  def handle_info({:curation_failed, _ref, basename, reason}, socket) do
    {:noreply, socket |> update(:undescribed, &(&1 + 1)) |> log_failure(basename, reason)}
  end

  def handle_info(:stop_sweep, socket) do
    Oban.cancel_all_jobs(from(j in Oban.Job, where: j.queue in ["ai_jobs", "conversion"]))
    # Their jobs are gone, so offer a retry instead of "describing…" forever.
    Photos.fail_pending("The import was stopped before this photo was described.")

    Oban.resume_queue(queue: :conversion)
    Oban.resume_queue(queue: :ai_jobs)

    {:noreply, socket}
  end

  def handle_info(_unhandled, socket), do: {:noreply, socket}

  # ── progress ──────────────────────────────────────────────────────────────

  # The job table decides whether an import is running, so progress survives a
  # reload and nothing that fails quietly can leave it running forever.
  defp refresh(socket) do
    progress = ImportStatus.snapshot()
    active? = ImportStatus.active?(progress)

    status =
      cond do
        active? -> :ingesting
        socket.assigns.status == :ingesting -> :done
        true -> socket.assigns.status
      end

    # After a reload the original total is gone; count what's left instead.
    total = max(socket.assigns.total, progress.left.convert + progress.left.describe)

    socket = socket |> cancel_tick() |> assign(progress: progress, status: status, total: total)

    if active? and connected?(socket),
      do: assign(socket, :tick, Process.send_after(self(), :tick, 1_000)),
      else: socket
  end

  defp cancel_tick(socket) do
    if socket.assigns.tick, do: Process.cancel_timer(socket.assigns.tick)
    assign(socket, :tick, nil)
  end

  defp log(socket, entry),
    do: update(socket, :activity_log, &Enum.take([entry | &1], 100))

  defp log_failure(socket, basename, reason) do
    socket
    |> log(%{
      filename: basename || "unknown",
      subject: reason || "failed",
      content_type: "—",
      status: :failed
    })
    |> refresh()
  end

  @doc false
  def duration(nil), do: nil
  def duration(ms) when ms < 10_000, do: "#{Float.round(ms / 1000, 1)}s"
  def duration(ms) when ms < 60_000, do: "#{round(ms / 1000)}s"

  def duration(ms) do
    minutes = round(ms / 60_000)
    if minutes < 60, do: "#{minutes} min", else: "#{div(minutes, 60)}h #{rem(minutes, 60)}m"
  end

  # Set by the desktop app where it chooses between the GPU and the CPU.
  defp vision_device, do: Orchestrator.Hardware.device()

  attr :label, :string, required: true
  attr :step, :atom, required: true
  attr :total, :integer, required: true
  attr :left, :integer, required: true
  attr :progress, :map, required: true
  attr :color, :string, required: true

  defp step(assigns) do
    left = min(assigns.left, assigns.total)

    assigns =
      assign(assigns,
        finished: assigns.total - left,
        percent: if(assigns.total > 0, do: 100 * (assigns.total - left) / assigns.total, else: 0),
        average: duration(assigns.progress.average_ms[assigns.step]),
        running: Enum.filter(assigns.progress.running, &(&1.step == assigns.step))
      )

    ~H"""
    <div>
      <div class="flex items-baseline justify-between gap-4 font-sans text-sm">
        <span class="font-medium">{@label}</span>
        <span class="tabular-nums text-ink-soft">
          {@finished} of {@total}
          <span :if={@average}>· about {@average} each</span>
        </span>
      </div>
      <div class="mt-2 h-3 overflow-hidden rounded-full bg-white">
        <div
          class={["h-full rounded-full transition-[width] duration-500", @color]}
          style={"width: #{@percent}%"}
        >
        </div>
      </div>
      <p :for={job <- @running} class="mt-1.5 truncate font-sans text-xs text-ink-soft">
        {job.file} · {duration(job.seconds * 1000)}
        <span :if={job.attempt > 1}>· try {job.attempt} of {job.max_attempts}</span>
      </p>
    </div>
    """
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <div class="min-h-screen bg-paper font-serif text-ink selection:bg-kitty">
      <Layouts.site_header active={:import} flash={@flash} />

      <div class="mx-auto max-w-3xl px-6 py-14 md:px-8">
        <h1 class="text-5xl font-black tracking-tight">Import photos</h1>
        <p class="mt-3 font-sans text-base text-ink-soft">
          Pick a folder. Fineshyt works on copies and leaves your originals where they are.
        </p>

        <form phx-submit="ingest" class="mt-10 mb-10 font-sans">
          <label for="dir_path" class="mb-2 block text-sm font-semibold">Folder</label>
          <div class="flex overflow-hidden rounded-2xl border border-line bg-white transition-colors focus-within:border-kitty focus-within:ring-2 focus-within:ring-kitty-soft">
            <input
              type="text"
              id="dir_path"
              name="dir_path"
              value={@dir_path}
              placeholder="Choose or paste a folder"
              phx-change="set_path"
              phx-debounce="200"
              autocomplete="off"
              spellcheck="false"
              class="min-w-0 flex-1 bg-transparent px-5 py-4 text-sm placeholder-ink-soft/70 focus:outline-none"
            />
            <button
              :if={@dir_path != ""}
              type="button"
              phx-click="set_path"
              phx-value-dir_path=""
              aria-label="Clear folder"
              class="px-4 text-ink-soft transition-colors hover:text-ink"
            >
              ×
            </button>
            <button
              :if={@can_browse}
              type="button"
              phx-click="browse_directory"
              class="shrink-0 border-l border-line px-6 text-sm font-semibold transition-colors hover:bg-kitty-soft"
            >
              Browse
            </button>
          </div>

          <div class="mt-3 flex flex-wrap gap-2">
            <button
              :for={path <- @suggested_paths}
              type="button"
              phx-click="set_path"
              phx-value-dir_path={path}
              class="rounded-full bg-cinna-soft px-3 py-1.5 text-xs transition-colors hover:bg-cinna/50"
            >
              {path}
            </button>
          </div>

          <div class="mt-8 grid grid-cols-1 gap-5 md:grid-cols-2">
            <div>
              <label for="project" class="mb-2 block text-sm font-semibold">
                Project <span class="font-normal text-ink-soft">(optional)</span>
              </label>
              <input
                type="text"
                id="project"
                name="project"
                value={@project}
                placeholder="e.g. Summer film roll"
                class="w-full rounded-2xl border border-line bg-white px-5 py-3 text-sm placeholder-ink-soft/70 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
              />
            </div>
            <div>
              <label for="sample" class="mb-2 block text-sm font-semibold">How many photos</label>
              <input
                type="number"
                id="sample"
                name="sample"
                value={@sample}
                min="1"
                max="14000"
                class="w-full rounded-2xl border border-line bg-white px-5 py-3 text-sm focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
              />
              <p class="mt-2 text-xs text-ink-soft">
                Picked at random from the ones you don't have yet.
              </p>
            </div>
          </div>

          <div class="mt-8 flex items-center justify-between gap-6">
            <p class="text-sm text-red-700">{@import_error}</p>
            <button
              :if={@status == :ingesting}
              type="button"
              phx-click="stop"
              class="shrink-0 rounded-full border border-line px-6 py-3 text-sm font-semibold text-red-700 transition-colors hover:border-red-300 hover:bg-red-50"
            >
              Stop import
            </button>
            <button
              :if={@status != :ingesting}
              type="submit"
              disabled={@dir_path == ""}
              class="shrink-0 rounded-full bg-kitty px-8 py-3 text-base font-bold transition-colors hover:bg-[#ff9fb6] disabled:cursor-not-allowed disabled:opacity-40"
            >
              {if @status == :done, do: "Import more", else: "Import"}
            </button>
          </div>
        </form>

        <%!-- Import progress --%>
        <section
          :if={@status in [:ingesting, :done]}
          id="import-progress"
          class="mb-10 rounded-3xl bg-kitty-soft p-6"
        >
          <%= cond do %>
            <% @status == :ingesting and @total == 0 -> %>
              <p class="font-sans text-lg font-bold">Looking through your folder…</p>
            <% @total == 0 -> %>
              <p class="font-sans text-lg font-bold">Nothing new to import</p>
              <p class="mt-1 font-sans text-sm">
                Every photo in that folder is already in your library.
              </p>
            <% true -> %>
              <% ready = max(@total - min(@progress.left.convert, @total) - @unreadable, 0) %>
              <div class="flex flex-wrap items-center justify-between gap-4">
                <div>
                  <p class="font-sans text-lg font-bold">
                    {ready} {if ready == 1, do: "photo", else: "photos"} ready to rate
                  </p>
                  <p class="mt-1 font-sans text-sm">
                    <%= if @status == :done do %>
                      All done.
                      <span :if={@more > 0}>
                        This folder has {@more} more new {if @more == 1, do: "photo", else: "photos"}.
                      </span>
                      <span :if={@unreadable > 0}>{@unreadable} couldn't be opened.</span>
                      <span :if={@undescribed > 0}>
                        {@undescribed} couldn't be described; you can retry them in the gallery.
                      </span>
                    <% else %>
                      You can start now. Descriptions and tags fill in as they're ready.
                    <% end %>
                  </p>
                </div>
                <.link
                  :if={ready > 0}
                  navigate={~p"/gallery"}
                  class="rounded-full bg-kitty px-5 py-2.5 font-sans text-sm font-bold hover:bg-[#ff9fb6] transition-colors"
                >
                  Open gallery
                </.link>
              </div>

              <div :if={@status == :ingesting} class="mt-6 space-y-5">
                <% undescribed = @progress.left.convert + @progress.left.describe %>
                <.step
                  label="Getting photos ready"
                  step={:convert}
                  left={@progress.left.convert}
                  total={@total}
                  progress={@progress}
                  color="bg-cinna"
                />
                <.step
                  label="Describing"
                  step={:describe}
                  left={undescribed}
                  total={@total}
                  progress={@progress}
                  color="bg-[#ff9fb6]"
                />
                <% average = @progress.average_ms.describe %>
                <p :if={average || vision_device()} class="font-sans text-xs text-ink-soft">
                  <span :if={average}>
                    About {duration(average * undescribed)} of describing left.
                  </span>
                  <span :if={vision_device()}>
                    Describing on: {vision_device()}.
                    <.link navigate={~p"/settings"} class="underline">Change</.link>
                  </span>
                </p>
              </div>

              <p :if={@progress.waiting} class="mt-4 font-sans text-xs text-[#a3324f]">
                Part of Fineshyt stopped, so your photos are waiting for it. They'll carry on
                once it's back. If that takes more than a few minutes, close Fineshyt and open it
                again.
              </p>
              <p :if={@progress.last_error} class="mt-4 font-sans text-xs text-[#a3324f]">
                Trying again after a problem: {@progress.last_error}
              </p>
          <% end %>
        </section>

        <%!-- Activity log --%>
        <%= if @activity_log != [] do %>
          <div class="overflow-hidden rounded-2xl border border-line bg-white">
            <div class="flex items-center justify-between px-4 py-2.5 border-b border-line">
              <span class="font-sans text-sm font-semibold">
                Activity
              </span>
              <button
                phx-click="clear_log"
                class="font-sans text-xs text-ink-soft transition-colors hover:text-ink"
              >
                Clear
              </button>
            </div>
            <div class="divide-y divide-line max-h-80 overflow-y-auto">
              <%= for entry <- @activity_log do %>
                <%= if Map.get(entry, :status) == :failed do %>
                  <div class="flex items-center gap-3 px-4 py-2 font-mono text-xs bg-red-50/50">
                    <span class="w-3 shrink-0 text-red-400">✗</span>
                    <span class="w-52 shrink-0 text-red-700 truncate">{entry.filename}</span>
                    <span class="flex-1 text-red-700 truncate">{entry.subject}</span>
                    <span class="shrink-0 font-sans text-xs text-red-700">
                      failed
                    </span>
                  </div>
                <% else %>
                  <div class="flex items-center gap-3 px-4 py-2 font-mono text-xs">
                    <span class="w-3 shrink-0 text-gray-300">·</span>
                    <span class="w-52 shrink-0 text-ink-soft truncate">{entry.filename}</span>
                    <span class="flex-1 text-ink truncate">{entry.subject}</span>
                    <span class="shrink-0 font-sans text-xs text-ink-soft">
                      {entry.content_type && String.replace(entry.content_type, "_", " ")}
                    </span>
                  </div>
                <% end %>
              <% end %>
            </div>
          </div>
        <% end %>
      </div>
    </div>
    """
  end
end
