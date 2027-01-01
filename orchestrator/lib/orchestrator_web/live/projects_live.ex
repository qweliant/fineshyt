defmodule OrchestratorWeb.ProjectsLive do
  use OrchestratorWeb, :live_view

  alias Orchestrator.{Collections, Originals, Photos}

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
     |> assign(:collections, [])}
  end

  @impl Phoenix.LiveView
  def handle_params(%{"p" => project} = params, _uri, socket) do
    {:noreply,
     socket
     |> assign(
       selected_project: project,
       export_open: params["export"] == "1"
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

  defp load_project(socket) do
    opts = [filter: :all, project: socket.assigns.selected_project]
    photos = Photos.list_photos([sort: :score_desc, page: 1] ++ opts)

    assign(socket,
      project_photos: photos,
      project_count: Photos.count_photos(opts),
      collections: Collections.list_with_covers(socket.assigns.selected_project)
    )
  end

  # ── pubsub ────────────────────────────────────────────────────────────────

  @impl Phoenix.LiveView
  def handle_info({:curation_complete, _ref, _metadata, _basename}, socket) do
    {:noreply, assign(socket, :projects, Photos.list_projects_with_covers())}
  end

  def handle_info(:export_started, socket), do: {:noreply, assign(socket, :export_open, false)}
  def handle_info({:originals, export}, socket), do: {:noreply, assign(socket, :export, export)}

  def handle_info({:photo_ready, _id}, socket) do
    {:noreply, assign(socket, :projects, Photos.list_projects_with_covers())}
  end

  def handle_info(_unhandled, socket), do: {:noreply, socket}

  # ── render ────────────────────────────────────────────────────────────────

  defp photos(1), do: "1 photo"
  defp photos(n), do: "#{n} photos"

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
          <button
            :if={@selected_project && @project_count > 0}
            type="button"
            phx-click="toggle_export"
            aria-expanded={to_string(@export_open)}
            class="mt-4 shrink-0 rounded-full bg-kitty px-6 py-3 font-sans text-sm font-semibold transition hover:brightness-95 md:mt-0"
          >
            Export originals
          </button>
        </div>

        <.live_component
          module={OrchestratorWeb.ExportPanel}
          id="export"
          name={@selected_project}
          scope={[project: @selected_project]}
          export={@export}
          open={@selected_project != nil and @export_open}
        />

        <div
          :if={@selected_project && @project_count > 0}
          class="mb-8 flex flex-wrap items-center gap-2 font-sans text-sm"
        >
          <span class="mr-1 text-ink-soft">Collections</span>
          <.link
            :for={%{collection: collection, count: count} <- @collections}
            navigate={~p"/collections/#{collection.id}"}
            class="rounded-full bg-kitty-soft px-4 py-1.5 transition-colors hover:brightness-95"
          >
            {collection.name} <span class="text-ink-soft">{count}</span>
          </.link>
          <.link
            navigate={~p"/gallery?project=#{@selected_project}"}
            class="rounded-full border border-dashed border-line px-4 py-1.5 text-ink-soft transition-colors hover:border-kitty hover:text-ink"
          >
            + Pick photos for one
          </.link>
        </div>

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
