defmodule OrchestratorWeb.ProjectsLive do
  use OrchestratorWeb, :live_view

  alias Orchestrator.{FolderPicker, Originals, Photos}

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Orchestrator.PubSub, "photo_updates")
      Originals.subscribe()
    end

    {:ok,
     socket
     |> assign(:selected_project, nil)
     |> assign(:project_photos, [])
     |> assign(:project_count, 0)
     |> assign(:projects, Photos.list_projects_with_covers())
     |> assign(:export, Originals.status())
     |> assign(:export_open, false)
     |> assign(:export_form, %{"folder" => "", "stars" => ""})
     |> assign(:export_error, nil)
     |> assign(:can_browse, FolderPicker.available?())}
  end

  @impl Phoenix.LiveView
  def handle_params(%{"p" => project} = params, _uri, socket) do
    {:noreply,
     socket
     |> assign(
       selected_project: project,
       export_open: params["export"] == "1",
       export_error: nil
     )
     |> load_project()}
  end

  def handle_params(_params, _uri, socket) do
    {:noreply, socket |> assign(:selected_project, nil) |> assign(:project_photos, [])}
  end

  # ── events ────────────────────────────────────────────────────────────────

  @impl Phoenix.LiveView
  def handle_event("remove_from_project", %{"id" => id}, socket) do
    Photos.set_project(String.to_integer(id), "")

    {:noreply, socket |> load_project() |> assign(:projects, Photos.list_projects_with_covers())}
  end

  def handle_event("toggle_export", _params, socket),
    do: {:noreply, update(socket, :export_open, &(not &1))}

  def handle_event("change_export", params, socket) do
    form = Map.take(params, ["folder", "stars"])
    {:noreply, socket |> update(:export_form, &Map.merge(&1, form)) |> assign(:export_error, nil)}
  end

  def handle_event("browse", _params, socket) do
    {:noreply,
     start_async(socket, :browse, fn -> FolderPicker.pick("Choose where to put the photos") end)}
  end

  def handle_event("export", params, socket) do
    form = Map.merge(socket.assigns.export_form, Map.take(params, ["folder", "stars"]))
    stars = if form["stars"] == "4", do: "4"
    folder = String.trim(form["folder"])
    socket = assign(socket, :export_form, form)

    case Originals.start(socket.assigns.selected_project, folder, stars) do
      :ok -> {:noreply, assign(socket, export_open: false, export_error: nil)}
      {:error, reason} -> {:noreply, assign(socket, :export_error, export_error(reason))}
    end
  end

  def handle_event("stop_export", _params, socket) do
    Originals.stop()
    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_async(:browse, {:ok, {:ok, folder}}, socket) do
    {:noreply,
     socket |> update(:export_form, &Map.put(&1, "folder", folder)) |> assign(:export_error, nil)}
  end

  def handle_async(:browse, {:ok, :cancelled}, socket), do: {:noreply, socket}

  def handle_async(:browse, _, socket) do
    error = "The folder window didn't open. Paste the folder's path instead."
    {:noreply, assign(socket, :export_error, error)}
  end

  defp export_error(:no_folder), do: "That folder doesn't exist. Choose another one."
  defp export_error(:no_photos), do: "No photos in this project have 4 stars or more."
  defp export_error(:busy), do: "Another export is still running. Wait for it, or stop it first."

  defp load_project(socket) do
    opts = [filter: :all, project: socket.assigns.selected_project]
    photos = Photos.list_photos([sort: :score_desc, page: 1] ++ opts)
    assign(socket, project_photos: photos, project_count: Photos.count_photos(opts))
  end

  # ── pubsub ────────────────────────────────────────────────────────────────

  @impl Phoenix.LiveView
  def handle_info({:curation_complete, _ref, _metadata, _basename}, socket) do
    {:noreply, assign(socket, :projects, Photos.list_projects_with_covers())}
  end

  def handle_info({:originals, export}, socket), do: {:noreply, assign(socket, :export, export)}

  def handle_info({:photo_ready, _id}, socket) do
    {:noreply, assign(socket, :projects, Photos.list_projects_with_covers())}
  end

  def handle_info(_unhandled, socket), do: {:noreply, socket}

  # ── render ────────────────────────────────────────────────────────────────

  defp photos(1), do: "1 photo"
  defp photos(n), do: "#{n} photos"

  attr :export, :map, required: true

  defp export_status(assigns) do
    export = assigns.export
    done = export.copied + export.already_there + length(export.missing) + length(export.failed)
    assigns = assign(assigns, done: done, percent: round(done * 100 / export.total))

    ~H"""
    <section
      id="export-status"
      class="mb-10 max-w-3xl rounded-3xl border border-line bg-white p-6 font-sans text-sm"
    >
      <div class="flex items-start justify-between gap-4">
        <p role="status" class="font-semibold">
          <%= case @export.state do %>
            <% :running -> %>
              Copying “{@export.project}”: {@done} of {@export.total}
            <% :done -> %>
              Finished exporting “{@export.project}”
            <% :stopped -> %>
              Stopped exporting “{@export.project}”
            <% :full -> %>
              There's no space left in that folder. Free some up, then export again to carry on.
            <% :crashed -> %>
              Something went wrong exporting “{@export.project}”. Export again to carry on.
          <% end %>
        </p>
        <button
          :if={@export.state == :running}
          type="button"
          phx-click="stop_export"
          class="shrink-0 rounded-full border border-line px-4 py-2 transition-colors hover:bg-kitty-soft"
        >
          Stop
        </button>
      </div>
      <div :if={@export.state == :running} class="mt-3 h-3 overflow-hidden rounded-full bg-kitty-soft">
        <div class="h-full rounded-full bg-kitty transition-[width]" style={"width: #{@percent}%"}>
        </div>
      </div>
      <p class="mt-2 text-ink-soft">
        {photos(@export.copied)} copied to
        <span class="select-all break-all text-ink">{@export.folder}</span><span :if={
          @export.already_there > 0
        }>, {@export.already_there} already there</span>.
      </p>
      <div :if={@export.missing != []} class="mt-4">
        <p class="font-semibold">
          {photos(length(@export.missing))} couldn't be found
        </p>
        <p class="text-ink-soft">
          Is the drive or card they came from plugged in? If so, they may have been moved.
        </p>
        <p class="mt-1 max-h-32 overflow-y-auto break-words">{Enum.join(@export.missing, ", ")}</p>
      </div>
      <div :if={@export.failed != []} class="mt-4">
        <p class="font-semibold">{photos(length(@export.failed))} couldn't be copied</p>
        <ul class="mt-1 max-h-32 overflow-y-auto">
          <li :for={{name, reason} <- @export.failed}>{name}: {failure(reason)}</li>
        </ul>
      </div>
    </section>
    """
  end

  defp failure(:eacces), do: "no permission to read it or to write to that folder"
  defp failure(:erofs), do: "that folder is read-only"
  defp failure(:efbig), do: "too big for that drive's format"
  defp failure(:incomplete), do: "the copy came out incomplete"
  defp failure(reason), do: reason |> :file.format_error() |> to_string()

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <div class="min-h-screen bg-paper font-serif text-ink">
      <Layouts.site_header active={:projects} flash={@flash} />

      <div class="px-6 py-8 md:px-10">
        <%!-- Title --%>
        <div class="mb-10 flex flex-col md:flex-row md:items-end justify-between">
          <div>
            <%= if @selected_project do %>
              <div class="mb-2">
                <.link
                  patch={~p"/projects"}
                  class="font-sans text-sm text-ink-soft transition-colors hover:text-ink"
                >
                  ← All projects
                </.link>
              </div>
              <h1 class="text-4xl font-black tracking-tight break-words">
                {@selected_project}
              </h1>
              <p class="mt-2 font-sans text-sm text-ink-soft">
                {photos(@project_count)}
                <span class="font-sans text-sm not-italic text-gray-400 ml-2">
                  ·
                  <.link
                    navigate={~p"/gallery?project=#{@selected_project}"}
                    class="underline hover:text-gray-600"
                  >
                    edit in gallery
                  </.link>
                </span>
              </p>
            <% else %>
              <h1 class="text-4xl font-black tracking-tight">Projects</h1>
              <p class="mt-2 font-sans text-sm text-ink-soft">
                {length(@projects)} project{if length(@projects) != 1, do: "s"}
              </p>
            <% end %>
          </div>
          <%= unless @selected_project do %>
            <div class="mt-4 md:mt-0 max-w-xs font-sans text-sm text-ink-soft md:text-right">
              Hover over a photo in the gallery to add it to a project.
            </div>
          <% end %>
        </div>

        <button
          :if={@selected_project && @project_count > 0}
          type="button"
          phx-click="toggle_export"
          aria-expanded={to_string(@export_open)}
          class="mb-6 w-full rounded-3xl bg-kitty px-8 py-7 font-sans text-2xl font-bold transition-colors hover:bg-[#ff9fb6]"
        >
          Export originals
        </button>

        <.export_status :if={@export} export={@export} />

        <form
          :if={@selected_project && @export_open}
          id="export-form"
          phx-change="change_export"
          phx-submit="export"
          class="mb-10 max-w-3xl rounded-3xl bg-kitty-soft p-6 font-sans text-sm"
        >
          <p>
            Copies the full-quality files from your camera to a folder, ready to edit or print.
            Your originals stay where they are.
          </p>

          <fieldset class="mt-5 flex flex-wrap gap-x-6 gap-y-2">
            <legend class="mb-2 font-semibold">Which photos</legend>
            <label class="flex cursor-pointer items-center gap-2">
              <input
                type="radio"
                name="stars"
                value=""
                checked={@export_form["stars"] != "4"}
                class="accent-ink"
              /> All of them
            </label>
            <label class="flex cursor-pointer items-center gap-2">
              <input
                type="radio"
                name="stars"
                value="4"
                checked={@export_form["stars"] == "4"}
                class="accent-ink"
              /> 4 stars and up
            </label>
          </fieldset>

          <label for="export-folder" class="mt-5 mb-2 block font-semibold">Copy them to</label>
          <div class="flex flex-wrap gap-3">
            <input
              id="export-folder"
              type="text"
              name="folder"
              value={@export_form["folder"]}
              autocomplete="off"
              placeholder="Choose a folder"
              class="min-w-0 flex-1 rounded-full border border-line bg-white px-5 py-3 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty"
            />
            <button
              :if={@can_browse}
              type="button"
              phx-click="browse"
              class="rounded-full border border-line bg-white px-6 py-3 transition-colors hover:border-kitty"
            >
              Browse
            </button>
            <button
              type="submit"
              disabled={String.trim(@export_form["folder"]) == ""}
              class="rounded-full bg-kitty px-6 py-3 font-semibold transition hover:brightness-95 disabled:cursor-not-allowed disabled:opacity-40"
            >
              Export
            </button>
          </div>
          <p :if={@export_error} role="alert" class="mt-3 text-[#a3324f]">{@export_error}</p>
        </form>

        <%!-- Project overview grid --%>
        <%= if is_nil(@selected_project) do %>
          <%= if @projects == [] do %>
            <div class="text-center py-24 text-gray-400 font-serif italic text-xl">
              <Layouts.bow class="mx-auto mb-5 h-10 w-16" /> No projects yet.
              <p class="mt-4 font-sans text-sm not-italic">
                In the <.link navigate={~p"/gallery"} class="border-b border-gray-400">gallery</.link>,
                hover over a photo and type a project name in the field at the bottom of the overlay.
              </p>
            </div>
          <% else %>
            <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-8">
              <%= for proj <- @projects do %>
                <div>
                  <.link navigate={~p"/projects?p=#{proj.name}"} class="group block">
                    <div class="relative mb-3 aspect-[4/3] overflow-hidden rounded-2xl bg-gray-100">
                      <%= if proj.cover_url do %>
                        <img
                          src={proj.cover_url}
                          alt={proj.name}
                          class="object-cover w-full h-full transition-transform duration-700 group-hover:scale-105"
                        />
                      <% else %>
                        <div class="w-full h-full flex items-center justify-center">
                          <span class="font-sans text-xs uppercase tracking-widest text-gray-300">
                            no photos yet
                          </span>
                        </div>
                      <% end %>
                      <div class="absolute inset-0 bg-[#111111]/0 group-hover:bg-[#111111]/20 transition-colors duration-300">
                      </div>
                    </div>
                    <div class="flex items-baseline justify-between">
                      <h2 class="font-serif text-xl font-bold tracking-tight group-hover:text-gray-600 transition-colors">
                        {proj.name}
                      </h2>
                      <span class="font-sans text-xs text-gray-400 uppercase tracking-widest">
                        {proj.count}
                      </span>
                    </div>
                  </.link>
                  <.link
                    navigate={~p"/projects?#{%{p: proj.name, export: 1}}"}
                    class="mt-3 block rounded-2xl bg-kitty px-6 py-4 text-center font-sans text-lg font-bold transition-colors hover:bg-[#ff9fb6]"
                  >
                    Export originals
                  </.link>
                </div>
              <% end %>
            </div>
          <% end %>

          <%!-- Project detail --%>
        <% else %>
          <%= if @project_photos == [] do %>
            <div class="text-center py-24 text-gray-400 font-serif italic text-xl">
              No photos in this project.
              <p class="mt-4 font-sans text-sm not-italic">
                <.link navigate={~p"/gallery"} class="border-b border-gray-400">Go to gallery</.link>
                to assign photos here.
              </p>
            </div>
          <% else %>
            <div class="grid grid-cols-2 md:grid-cols-3 lg:grid-cols-4 gap-4">
              <%= for photo <- @project_photos do %>
                <div class="group relative aspect-square overflow-hidden rounded-xl bg-gray-100">
                  <img
                    src={photo.url}
                    alt={photo.subject || "Photo"}
                    class="object-cover w-full h-full transition-transform duration-500 group-hover:scale-105"
                  />

                  <%!-- Badges --%>
                  <div class="absolute top-2 right-2 flex flex-col items-end gap-1">
                    <%= if photo.preference_score != nil do %>
                      <div class={[
                        "rounded-full px-2.5 py-1 font-sans text-xs font-bold tabular-nums",
                        photo.preference_score >= 70 && "bg-kuromi text-white",
                        photo.preference_score < 70 && "bg-white/90 text-ink"
                      ]}>
                        {photo.preference_score}
                      </div>
                    <% end %>
                    <%= if photo.user_rating do %>
                      <div class="rounded-full bg-white/90 px-2.5 py-1 font-sans text-xs text-ink">
                        {String.duplicate("★", photo.user_rating)}
                      </div>
                    <% end %>
                  </div>

                  <%!-- Hover overlay --%>
                  <div class="absolute inset-0 bg-[#111111]/75 opacity-0 group-hover:opacity-100 transition-opacity duration-300 flex flex-col justify-end p-4">
                    <p class="text-[#fcfbf9] font-serif text-sm leading-snug mb-3">{photo.subject}</p>
                    <div class="flex items-center justify-between">
                      <.link
                        navigate={~p"/gallery"}
                        class="font-sans text-[10px] uppercase tracking-widest text-gray-400 hover:text-gray-200 transition-colors"
                      >
                        edit →
                      </.link>
                      <button
                        phx-click="remove_from_project"
                        phx-value-id={photo.id}
                        data-confirm="Remove from project?"
                        class="font-sans text-[9px] uppercase tracking-widest text-gray-500 hover:text-red-400 border border-gray-700 hover:border-red-600 px-2 py-1 transition-colors"
                      >
                        remove
                      </button>
                    </div>
                  </div>
                </div>
              <% end %>
            </div>
          <% end %>
        <% end %>
      </div>
    </div>
    """
  end
end
