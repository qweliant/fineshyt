defmodule OrchestratorWeb.ReviewLive do
  @moduledoc """
  One photo at a time at `/review`: give it stars, reject it, move on.

  Two modes, picked with `?mode=`:

    * `:cull`, shown as "New photos": photos with no rating yet.
    * `:rate`, shown as "Second look": rated photos, lowest rating first.

  The queue is a list of photo ids, as it can hold the whole library. Only the
  photo on screen and the one after it are loaded. An `:index` just past the end
  of the queue is the closing page, where `:photo` is `nil`.

  Rating leaves the photo on screen, and in the queue, unless "Go to next after
  rating" is on. Rejecting takes it out of the queue.

  Shortcuts come from the `.ReviewKeys` hook, not `phx-window-keydown`, which
  also fires for letters typed in a text field. The list is in `shortcuts/0`.
  """

  use OrchestratorWeb, :live_view

  alias Orchestrator.Photos
  alias OrchestratorWeb.CollectDialog

  @gone "That photo was deleted in another window."

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Review",
       projects: Photos.list_projects(),
       project_input: "",
       advance?: false,
       show_help: false,
       # Ids in the "Add to…" window, or nil when it's closed.
       collecting: nil,
       # What can be undone, latest first.
       undo: []
     )
     |> load_queue(parse_mode(params["mode"]))
     |> go_to(0)
     |> attach_hook(:still_there, :handle_event, &still_there/3)}
  end

  # Another window may have deleted the photo on screen for good.
  defp still_there(_event, _params, %{assigns: %{photo: %{id: id}, index: index}} = socket) do
    if Photos.exists?(id),
      do: {:cont, socket},
      else: {:halt, socket |> assign(:collecting, nil) |> go_to(index) |> assign(:notice, @gone)}
  end

  defp still_there(_event, _params, socket), do: {:cont, socket}

  defp parse_mode("rate"), do: :rate
  defp parse_mode(_), do: :cull

  defp load_queue(socket, mode) do
    queue = if mode == :rate, do: Photos.rate_queue_ids(), else: Photos.cull_queue_ids()
    socket |> assign(mode: mode, queue: queue) |> count()
  end

  defp count(socket),
    do: assign(socket, cull_count: Photos.count_pending_cull(), rated_count: Photos.count_rated())

  defp go_to(socket, index) do
    queue = socket.assigns.queue
    index = index |> max(0) |> min(length(queue))
    ids = Enum.slice(queue, index, 2)
    photos = Photos.list_by_ids_ordered(ids)

    if length(photos) == length(ids) do
      assign(socket,
        index: index,
        photo: Enum.at(photos, 0),
        next: Enum.at(photos, 1),
        notice: nil
      )
    else
      # Deleted since the queue was made, for example in another window.
      gone = ids -- Enum.map(photos, & &1.id)
      socket |> assign(:queue, queue -- gone) |> go_to(index)
    end
  end

  # ── events ────────────────────────────────────────────────────────────────

  # The open window has the keyboard.
  @impl Phoenix.LiveView
  def handle_event("key", _params, %{assigns: %{collecting: [_ | _]}} = socket),
    do: {:noreply, socket}

  def handle_event("key", %{"key" => key}, %{assigns: %{show_help: true}} = socket),
    do: {:noreply, assign(socket, :show_help, key not in ["?", "Escape"])}

  def handle_event("key", %{"key" => key}, socket) do
    socket =
      case key do
        k when k in ["ArrowRight", " "] -> move(socket, 1)
        "ArrowLeft" -> move(socket, -1)
        k when k in ~w(1 2 3 4 5) -> rate(socket, String.to_integer(k))
        k when k in ~w(p P) -> rate(socket, 5)
        k when k in ~w(u U 0) -> rate(socket, nil)
        k when k in ~w(x X) -> reject(socket)
        k when k in ~w(z Z) -> undo(socket)
        "?" -> assign(socket, :show_help, true)
        _ -> socket
      end

    {:noreply, socket}
  end

  def handle_event("nav", %{"dir" => "next"}, socket), do: {:noreply, move(socket, 1)}
  def handle_event("nav", %{"dir" => "prev"}, socket), do: {:noreply, move(socket, -1)}

  def handle_event("rate", %{"value" => stars}, socket) when stars in ~w(1 2 3 4 5),
    do: {:noreply, rate(socket, String.to_integer(stars))}

  def handle_event("unrate", _, socket), do: {:noreply, rate(socket, nil)}
  def handle_event("reject", _, socket), do: {:noreply, reject(socket)}
  def handle_event("undo", _, socket), do: {:noreply, undo(socket)}

  def handle_event("toggle_advance", _, socket),
    do: {:noreply, update(socket, :advance?, &(!&1))}

  def handle_event("toggle_help", _, socket),
    do: {:noreply, update(socket, :show_help, &(!&1))}

  def handle_event("set_mode", %{"mode" => mode}, socket),
    do: {:noreply, socket |> load_queue(parse_mode(mode)) |> go_to(0)}

  def handle_event("collect", _, %{assigns: %{photo: %{id: id}}} = socket),
    do: {:noreply, assign(socket, :collecting, [id])}

  # Kept so that clearing it after saving empties the field.
  def handle_event("project_input", %{"name" => name}, socket),
    do: {:noreply, assign(socket, :project_input, name)}

  def handle_event("save_project", %{"name" => name}, socket) do
    case String.trim(name) do
      "" -> {:noreply, socket}
      name -> {:noreply, set_project(socket, name, "Now in #{name}")}
    end
  end

  def handle_event("set_project", %{"name" => name}, socket),
    do: {:noreply, set_project(socket, name, "Now in #{name}")}

  def handle_event("clear_project", _, socket),
    do: {:noreply, set_project(socket, "", "Taken out of its project")}

  @impl Phoenix.LiveView
  def handle_info({:collected, message, _new}, socket) do
    # Shows the photo again, as it may have a new project.
    {:noreply,
     socket
     |> go_to(socket.assigns.index)
     |> assign(collecting: nil, notice: message, projects: Photos.list_projects())}
  end

  def handle_info(:close_collect, socket), do: {:noreply, assign(socket, :collecting, nil)}

  # ── decisions ─────────────────────────────────────────────────────────────

  defp move(socket, step), do: go_to(socket, socket.assigns.index + step)

  defp rate(%{assigns: %{photo: nil}} = socket, _stars), do: socket

  defp rate(%{assigns: %{photo: photo, advance?: advance?}} = socket, stars) do
    socket =
      if stars == photo.user_rating do
        socket
      else
        {:ok, updated} = save_rating(photo.id, stars)
        socket |> remember({:rating, photo.user_rating}) |> assign(:photo, updated) |> count()
      end

    cond do
      stars == nil -> assign(socket, :notice, "Stars cleared")
      advance? -> socket |> move(1) |> assign(:notice, "Last photo: #{stars(stars)}")
      true -> assign(socket, :notice, stars(stars))
    end
  end

  defp save_rating(id, stars) do
    with {:ok, photo} <- Photos.override_curation(id, %{user_rating: stars}) do
      # A unique job, so a burst of ratings retrains once.
      if stars do
        %{trigger: "rating_change"}
        |> Orchestrator.Workers.PreferenceTrainWorker.new()
        |> Oban.insert()
      end

      {:ok, photo}
    end
  end

  defp reject(%{assigns: %{photo: nil}} = socket), do: socket

  defp reject(%{assigns: %{photo: photo, queue: queue, index: index}} = socket) do
    {:ok, _} = Photos.reject_photo(photo.id)

    socket
    |> remember(:reject)
    |> assign(:queue, List.delete_at(queue, index))
    |> count()
    |> go_to(index)
    |> assign(:notice, "Last photo: rejected")
  end

  defp remember(%{assigns: %{photo: photo, mode: mode, index: index}} = socket, change) do
    entry = %{id: photo.id, change: change, mode: mode, index: index}
    update(socket, :undo, &[entry | &1])
  end

  defp undo(%{assigns: %{undo: []}} = socket), do: socket

  defp undo(%{assigns: %{undo: [last | rest]}} = socket) do
    there? = Photos.exists?(last.id)

    result =
      case last.change do
        _ when not there? -> {:error, :gone}
        :reject -> Photos.restore_photo(last.id)
        {:rating, stars} -> save_rating(last.id, stars)
      end

    case result do
      {:ok, _} ->
        socket |> assign(:undo, rest) |> return_to(last) |> assign(:notice, "Undone")

      {:error, _} ->
        # Nor can anything done to it earlier be undone.
        socket
        |> assign(:undo, Enum.reject(rest, &(&1.id == last.id)))
        |> assign(:notice, "That photo can't be brought back. Its file may be gone.")
    end
  end

  defp return_to(socket, %{id: id, mode: mode, index: index}) do
    socket = if mode == socket.assigns.mode, do: count(socket), else: load_queue(socket, mode)
    queue = socket.assigns.queue
    queue = if id in queue, do: queue, else: List.insert_at(queue, index, id)

    socket |> assign(:queue, queue) |> go_to(Enum.find_index(queue, &(&1 == id)))
  end

  defp set_project(%{assigns: %{photo: nil}} = socket, _name, _notice), do: socket

  defp set_project(socket, name, notice) do
    {:ok, photo} = Photos.set_project(socket.assigns.photo.id, name)

    assign(socket,
      photo: photo,
      project_input: "",
      projects: Photos.list_projects(),
      notice: notice
    )
  end

  # ── render ────────────────────────────────────────────────────────────────

  defp stars(1), do: "1 star"
  defp stars(n), do: "#{n} stars"

  defp photos(1), do: "1 photo"
  defp photos(n), do: "#{n} photos"

  defp scores(photo) do
    for {label, score} <- [
          {"Your taste", photo.preference_score},
          {"Sharpness", photo.sharpness_score},
          {"Exposure", photo.exposure_score}
        ],
        score,
        do: {label, score}
  end

  defp shortcuts do
    [
      {"← →", "Previous and next photo"},
      {"Space", "Next photo"},
      {"1 – 5", "Give it stars"},
      {"P", "Pick it (5 stars)"},
      {"U or 0", "Clear its stars"},
      {"X", "Reject it"},
      {"Z", "Undo the last rating or reject"},
      {"?", "Show or hide this list"},
      {"Esc", "Close this list"}
    ]
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <div
      id="review"
      phx-hook=".ReviewKeys"
      class="flex min-h-dvh flex-col bg-paper font-sans text-sm text-ink lg:h-dvh"
    >
      <Layouts.site_header active={:review} flash={@flash} />
      <h1 class="sr-only">Review</h1>

      <div class="flex flex-wrap items-center gap-x-5 gap-y-3 px-4 py-3 md:px-6">
        <div class="flex gap-1 rounded-full border border-line bg-white p-1">
          <button
            :for={
              {mode, name, count} <- [
                {:cull, "New photos", @cull_count},
                {:rate, "Second look", @rated_count}
              ]
            }
            phx-click="set_mode"
            phx-value-mode={mode}
            aria-pressed={to_string(@mode == mode)}
            class={[
              "rounded-full px-4 py-1.5 transition-colors",
              if(@mode == mode,
                do: "bg-kitty font-semibold",
                else: "text-ink-soft hover:bg-kitty-soft hover:text-ink"
              )
            ]}
          >
            {name} <span class="tabular-nums">{count}</span>
          </button>
        </div>
        <p class="min-w-0 flex-1 basis-64 text-ink-soft">
          {if @mode == :cull,
            do: "Photos without stars yet. Rate the ones you like, reject the ones you don't.",
            else: "Photos you've rated, lowest first, in case you've changed your mind."}
        </p>
        <button
          phx-click="toggle_advance"
          role="switch"
          aria-checked={to_string(@advance?)}
          class="flex items-center gap-2"
        >
          <span class={[
            "flex h-6 w-10 rounded-full border p-0.5 transition-colors",
            if(@advance?,
              do: "justify-end border-kitty bg-kitty",
              else: "border-ink-soft/50 bg-white"
            )
          ]}>
            <span class={["size-4.5 rounded-full", if(@advance?, do: "bg-white", else: "bg-ink-soft")]} />
          </span>
          Go to next after rating
        </button>
        <button
          phx-click="toggle_help"
          class="rounded-full border border-line bg-white px-4 py-2 transition-colors hover:bg-kitty-soft"
        >
          Shortcuts
        </button>
      </div>

      <.finish :if={!@photo} {assigns} />
      <div
        :if={@photo}
        class="grid min-h-0 flex-1 grid-cols-1 gap-4 px-4 pb-4 md:px-6 lg:grid-cols-[minmax(0,1fr)_20rem]"
      >
        <.stage {assigns} />
        <.details photo={@photo} projects={@projects} project_input={@project_input} />
      </div>

      <.help :if={@show_help} />
      <.live_component
        :if={@collecting}
        module={CollectDialog}
        id="collect-dialog"
        photo_ids={@collecting}
      />

      <script :type={Phoenix.LiveView.ColocatedHook} name=".ReviewKeys">
        export default {
          mounted() {
            this.onKey = e => {
              const field = e.target.closest?.("input, textarea, select, [contenteditable]")
              if (field) {
                if (e.key === "Escape") field.blur()
                return
              }
              if (e.metaKey || e.ctrlKey || e.altKey) return
              // Space presses a button reached with Tab.
              if (e.key === " " && e.target.closest?.("button, a")) return
              // Holding a key down may flip through photos, but not reject them all.
              if (e.repeat && !["ArrowLeft", "ArrowRight", " "].includes(e.key)) return
              if (e.key === " ") e.preventDefault()
              this.pushEvent("key", {key: e.key})
            }
            window.addEventListener("keydown", this.onKey)

            // A clicked button keeps the focus, and Space would press it again.
            // Clicks made with the keyboard have no detail.
            this.el.addEventListener("click", e => {
              if (e.detail > 0) e.target.closest("button")?.blur()
            })
            // Back to the shortcuts once a project's name is in.
            this.el.addEventListener("submit", e => {
              if (e.target.id === "project-form") document.activeElement?.blur()
            })
          },
          destroyed() {
            window.removeEventListener("keydown", this.onKey)
          }
        }
      </script>
    </div>
    """
  end

  # Neutral gray on purpose: color next to a photo changes how it looks.
  defp stage(assigns) do
    ~H"""
    <section
      aria-label="Photo"
      class="flex h-[75dvh] min-h-0 flex-col overflow-hidden rounded-3xl bg-neutral-900 text-neutral-200 lg:h-auto"
    >
      <div class="flex items-center gap-4 px-5 py-3 text-xs text-neutral-400">
        <p class="min-w-0 flex-1 truncate">{Path.basename(@photo.file_path || "")}</p>
        <p role="status" class="truncate text-sm text-white">{@notice}</p>
        <p class="flex-1 shrink-0 text-right tabular-nums">
          {@index + 1} of {length(@queue)} · {if @mode == :cull,
            do: @cull_count,
            else: length(@queue) - @index - 1} left
        </p>
      </div>
      <div
        role="progressbar"
        aria-label="How far through these photos you are"
        aria-valuemin="0"
        aria-valuemax={length(@queue)}
        aria-valuenow={@index + 1}
        class="mx-5 h-1 shrink-0 overflow-hidden rounded-full bg-white/10"
      >
        <div
          class="h-full rounded-full bg-neutral-400"
          style={"width: #{(@index + 1) / length(@queue) * 100}%"}
        />
      </div>

      <div class="relative flex min-h-0 flex-1 p-4">
        <%!-- The id swaps the whole element, so the last photo never lingers
              on screen under this one's stars. --%>
        <img
          :if={@photo.url}
          id={"review-photo-#{@photo.id}"}
          src={@photo.url}
          alt={@photo.subject || "Photo"}
          class="m-auto max-h-full max-w-full object-contain"
        />
        <p :if={!@photo.url} class="m-auto">This photo's picture is missing.</p>
        <img :if={@next && @next.url} id="review-next" src={@next.url} alt="" class="hidden" />

        <%!-- The edges of the photo turn the page too. --%>
        <button
          :for={{dir, side, arrow} <- [{"prev", "left-0", "←"}, {"next", "right-0", "→"}]}
          :if={dir == "next" or @index > 0}
          phx-click="nav"
          phx-value-dir={dir}
          tabindex="-1"
          aria-hidden="true"
          class={[
            "absolute inset-y-0 flex w-1/5 cursor-pointer items-center px-4 opacity-0 transition-opacity hover:opacity-100",
            side,
            dir == "next" && "justify-end"
          ]}
        >
          <span class="flex size-10 items-center justify-center rounded-full bg-black/60 text-lg text-white">
            {arrow}
          </span>
        </button>
      </div>

      <div class="flex flex-wrap items-center justify-center gap-2 px-4 pt-1 pb-4">
        <button phx-click="nav" phx-value-dir="prev" disabled={@index == 0} class={stage_button()}>
          ← Previous
        </button>
        <div role="group" aria-label="Stars" class="flex px-1">
          <button
            :for={star <- 1..5}
            phx-click="rate"
            phx-value-value={star}
            aria-label={stars(star)}
            aria-pressed={to_string(@photo.user_rating == star)}
            class={[
              "px-1 text-3xl leading-none transition-colors hover:text-purin",
              if((@photo.user_rating || 0) >= star, do: "text-purin", else: "text-neutral-500")
            ]}
          >
            ★
          </button>
        </div>
        <button phx-click="unrate" disabled={!@photo.user_rating} class={stage_button()}>
          Clear
        </button>
        <button phx-click="reject" class={stage_button()}>Reject</button>
        <button phx-click="undo" disabled={@undo == []} class={stage_button()}>Undo</button>
        <button
          phx-click="nav"
          phx-value-dir="next"
          class="shrink-0 rounded-full bg-kitty px-5 py-2 font-semibold text-ink transition hover:brightness-95"
        >
          Next →
        </button>
      </div>
    </section>
    """
  end

  defp stage_button do
    "shrink-0 rounded-full bg-white/10 px-4 py-2 transition-colors hover:bg-white/20 disabled:opacity-40 disabled:hover:bg-white/10"
  end

  defp details(assigns) do
    ~H"""
    <aside
      aria-label="About this photo"
      class="flex min-h-0 flex-col overflow-hidden rounded-3xl border border-line bg-white"
    >
      <div class="min-h-0 flex-1 space-y-6 p-5 lg:overflow-y-auto">
        <div>
          <h2 class="break-words font-serif text-xl leading-snug font-bold">
            {@photo.subject ||
              if(@photo.curation_status == "pending", do: "Describing…", else: "No description yet")}
          </h2>
          <dl class="mt-3 space-y-2">
            <div
              :for={
                {label, text} <- [{"Mood", @photo.artistic_mood}, {"Light", @photo.lighting_critique}]
              }
              :if={text}
            >
              <dt class="text-xs text-ink-soft">{label}</dt>
              <dd class="break-words">{text}</dd>
            </div>
          </dl>
          <ul
            :if={@photo.suggested_tags not in [nil, []]}
            aria-label="Tags"
            class="mt-4 flex flex-wrap gap-1.5"
          >
            <li
              :for={tag <- @photo.suggested_tags}
              class="rounded-full bg-kitty-soft px-3 py-1 text-xs break-words"
            >
              {String.downcase(tag)}
            </li>
          </ul>
        </div>

        <dl :if={scores(@photo) != []} class="space-y-2">
          <div :for={{label, score} <- scores(@photo)} class="flex items-center gap-3">
            <dt class="w-20 shrink-0 text-ink-soft">{label}</dt>
            <dd class="flex flex-1 items-center gap-3">
              <span class="h-1.5 flex-1 overflow-hidden rounded-full bg-cinna-soft">
                <span class="block h-full rounded-full bg-cinna" style={"width: #{score}%"} />
              </span>
              <span class="w-7 text-right tabular-nums">{score}</span>
            </dd>
          </div>
        </dl>

        <div>
          <h3 class="mb-2 font-semibold">Project</h3>
          <div :if={@projects != []} class="mb-3 flex max-h-40 flex-wrap gap-1.5 overflow-y-auto">
            <button
              phx-click="clear_project"
              aria-pressed={to_string(@photo.project in [nil, ""])}
              class={project_chip(@photo.project in [nil, ""])}
            >
              None
            </button>
            <button
              :for={project <- @projects}
              phx-click="set_project"
              phx-value-name={project}
              aria-pressed={to_string(@photo.project == project)}
              class={project_chip(@photo.project == project)}
            >
              {project}
            </button>
          </div>
          <form
            id="project-form"
            phx-change="project_input"
            phx-submit="save_project"
            class="flex gap-2"
          >
            <input
              id="project-name"
              type="text"
              name="name"
              value={@project_input}
              aria-label="New project's name"
              placeholder="New project"
              autocomplete="off"
              phx-debounce="200"
              class="min-w-0 flex-1 rounded-full border border-line bg-white px-4 py-2 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
            />
            <button
              type="submit"
              class="shrink-0 rounded-full border border-line px-4 py-2 transition-colors hover:bg-kitty-soft"
            >
              Set
            </button>
          </form>
        </div>
      </div>

      <div class="border-t border-line p-4">
        <button
          phx-click="collect"
          class="w-full rounded-full border border-line px-5 py-2.5 font-semibold transition-colors hover:bg-kitty-soft"
        >
          Add to…
        </button>
      </div>
    </aside>
    """
  end

  defp project_chip(on?) do
    [
      "max-w-full truncate rounded-full border px-3 py-1 text-xs transition-colors",
      if(on?,
        do: "border-kitty bg-kitty-soft font-semibold",
        else: "border-line text-ink-soft hover:border-kitty hover:text-ink"
      )
    ]
  end

  # Shown for an empty queue, and after the last photo of any other.
  defp finish(assigns) do
    {title, text} =
      case assigns do
        %{mode: :cull, cull_count: 0, rated_count: 0, undo: []} ->
          {"No photos to review yet", "Import some, and they'll be waiting for you here."}

        %{mode: :cull, cull_count: 0} ->
          {"All caught up!", "Every photo has its stars or was rejected."}

        %{mode: :cull, cull_count: n} ->
          {"That was the last one", "#{photos(n)} still without stars."}

        %{rated_count: 0} ->
          {"Nothing to look at again yet", "Photos you give stars to will show up here."}

        _ ->
          {"That was the last one", "You've taken a second look at all your rated photos."}
      end

    assigns = assign(assigns, title: title, text: text)

    ~H"""
    <div class="flex flex-1 flex-col items-center justify-center px-6 py-16 text-center">
      <Layouts.bow class="mb-5 h-10 w-16" />
      <h2 class="font-serif text-3xl font-black tracking-tight">{@title}</h2>
      <p class="mt-2 text-base text-ink-soft">{@text}</p>
      <p :if={@notice} role="status" class="mt-4">{@notice}</p>
      <div class="mt-8 flex flex-wrap justify-center gap-3">
        <button
          :if={@cull_count > 0}
          phx-click="set_mode"
          phx-value-mode="cull"
          class={finish_button(true)}
        >
          {if @mode == :cull, do: "Keep going", else: "Rate new photos"}
        </button>
        <.link :if={@cull_count == 0} navigate={~p"/"} class={finish_button(@rated_count == 0)}>
          Import photos
        </.link>
        <button
          :if={@rated_count > 0}
          phx-click="set_mode"
          phx-value-mode="rate"
          class={finish_button(@cull_count == 0)}
        >
          {if @mode == :cull, do: "Take a second look", else: "Start again"}
        </button>
        <button :if={@queue != []} phx-click="nav" phx-value-dir="prev" class={finish_button(false)}>
          ← Previous photo
        </button>
        <button :if={@undo != []} phx-click="undo" class={finish_button(false)}>Undo</button>
        <.link navigate={~p"/gallery"} class={finish_button(false)}>Open the gallery</.link>
      </div>
    </div>
    """
  end

  defp finish_button(true),
    do: "rounded-full bg-kitty px-6 py-3 font-semibold transition hover:brightness-95"

  defp finish_button(false),
    do: "rounded-full border border-line bg-white px-6 py-3 transition-colors hover:bg-kitty-soft"

  defp help(assigns) do
    ~H"""
    <div
      id="review-help"
      phx-click="toggle_help"
      class="fixed inset-0 z-50 overflow-y-auto bg-ink/40 p-4 md:p-10"
    >
      <.focus_wrap
        id="review-help-focus"
        role="dialog"
        aria-modal="true"
        aria-label="Keyboard shortcuts"
        class="mx-auto max-w-md rounded-3xl bg-paper p-6 shadow-2xl"
      >
        <div class="flex items-center justify-between gap-4">
          <h2 class="font-serif text-2xl font-black tracking-tight">Keyboard shortcuts</h2>
          <button phx-click="toggle_help" class="rounded-full bg-kitty px-5 py-2 font-semibold">
            Done
          </button>
        </div>
        <dl class="mt-5 space-y-3">
          <div :for={{key, what} <- shortcuts()} class="flex items-center gap-4">
            <dt class="w-20 shrink-0">
              <kbd class="rounded-lg border border-line bg-white px-2 py-1 font-sans text-xs font-semibold">
                {key}
              </kbd>
            </dt>
            <dd>{what}</dd>
          </div>
        </dl>
        <p class="mt-5 text-xs text-ink-soft">
          Shortcuts wait while you're typing. Rejected photos stay in the gallery under Rejected.
        </p>
      </.focus_wrap>
    </div>
    """
  end
end
