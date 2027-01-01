defmodule OrchestratorWeb.CollectDialog do
  @moduledoc """
  The "Add to…" window, for collections and the project. The page gives `:photo_ids`, and gets
  `:collected` when photos went in or out of one, `{:collected_in, it}`
  when they went in a new one, and `:close_collect`.
  """

  use OrchestratorWeb, :live_component

  alias Orchestrator.{Collections, Photos}
  alias Orchestrator.Collections.Type

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, error: nil, project_saved: false)}

  @impl Phoenix.LiveComponent
  def update(assigns, socket), do: {:ok, socket |> assign(assigns) |> load()}

  defp load(socket) do
    assign(socket,
      collections: Collections.list(),
      counts: Collections.counts(socket.assigns.photo_ids),
      projects: Photos.list_projects(),
      project: shared_project(socket.assigns.photo_ids)
    )
  end

  # The photos' project, if they all have the same one.
  defp shared_project(ids) do
    case ids |> Photos.list_by_ids_ordered() |> Enum.map(&(&1.project || "")) |> Enum.uniq() do
      [project] -> project
      _ -> ""
    end
  end

  @impl Phoenix.LiveComponent
  def handle_event("project", %{"project" => project}, socket) do
    {:ok, _} = Photos.bulk_set_project(socket.assigns.photo_ids, String.trim(project))
    send(self(), :collected)
    {:noreply, socket |> load() |> assign(:project_saved, true)}
  end

  def handle_event("toggle", %{"id" => id}, socket) do
    %{photo_ids: ids, counts: counts, collections: collections} = socket.assigns
    collection = Enum.find(collections, &("#{&1.id}" == id))

    if collection do
      if counts[collection.id] == length(ids),
        do: Collections.remove(collection, ids),
        else: Collections.add(collection, ids)

      send(self(), :collected)
    end

    {:noreply, load(socket)}
  end

  def handle_event("create", %{"name" => name, "type" => type}, socket) do
    ids = socket.assigns.photo_ids

    with {:ok, collection} <- Collections.create(%{name: name, type: type}) do
      Collections.add(collection, ids)
      send(self(), {:collected_in, collection})
      {:noreply, socket}
    else
      {:error, %{errors: [{_, {message, _}} | _]}} -> {:noreply, assign(socket, :error, message)}
    end
  end

  def handle_event("close", _params, socket) do
    send(self(), :close_collect)
    {:noreply, socket}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div
      id={@id}
      class="fixed inset-0 z-[60] overflow-y-auto bg-ink/40 p-4 font-sans text-sm text-ink md:p-10"
      phx-window-keydown="close"
      phx-key="Escape"
      phx-target={@myself}
    >
      <.focus_wrap
        id="collect-focus"
        role="dialog"
        aria-modal="true"
        aria-label="Add to a collection or project"
        phx-click-away="close"
        phx-target={@myself}
        class="mx-auto max-w-md rounded-3xl bg-paper p-6 shadow-2xl"
      >
        <div class="flex items-start justify-between gap-4">
          <h2 class="font-serif text-2xl font-black tracking-tight">
            Add {if length(@photo_ids) == 1, do: "this photo", else: "#{length(@photo_ids)} photos"} to…
          </h2>
          <button
            type="button"
            phx-click="close"
            phx-target={@myself}
            class="shrink-0 rounded-full bg-kitty px-5 py-2 font-semibold"
          >
            Done
          </button>
        </div>

        <h3 class="mt-5 font-semibold">
          Collections <span class="font-normal text-ink-soft">as many as you like</span>
        </h3>
        <ul :if={@collections != []} class="mt-2 max-h-60 space-y-2 overflow-y-auto">
          <li :for={collection <- @collections}>
            <% count = @counts[collection.id] || 0 %>
            <% all? = count == length(@photo_ids) %>
            <button
              type="button"
              phx-click="toggle"
              phx-value-id={collection.id}
              phx-target={@myself}
              aria-pressed={to_string(all?)}
              class={[
                "flex w-full items-center gap-3 rounded-2xl border px-4 py-3 text-left transition-colors hover:border-kitty",
                if(all?, do: "border-kitty bg-kitty-soft", else: "border-line bg-white")
              ]}
            >
              <span class={[
                "flex size-6 shrink-0 items-center justify-center rounded-full border-2 text-xs font-bold",
                if(all?, do: "border-kitty bg-kitty", else: "border-line")
              ]}>
                {if all?, do: "✓"}
              </span>
              <span class="min-w-0 flex-1 break-words font-semibold">{collection.name}</span>
              <span class="shrink-0 text-xs text-ink-soft">
                {if count > 0 and !all?,
                  do: "has #{count} of them",
                  else: if(collection.type != :set, do: Type.get(collection.type).name)}
              </span>
            </button>
          </li>
        </ul>

        <form id="collect-form" phx-submit="create" phx-target={@myself} class="mt-4">
          <p class="mb-2 text-ink-soft">
            {if @collections == [], do: "Name your first one", else: "Or a new one"}
          </p>
          <input
            type="text"
            name="name"
            aria-label="New collection's name"
            placeholder="Orange flowers"
            autocomplete="off"
            maxlength="100"
            class="w-full rounded-full border border-line bg-white px-5 py-3 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
          />
          <div class="mt-3 flex gap-3">
            <select
              name="type"
              aria-label="What it's for"
              class="min-w-0 flex-1 rounded-full border border-line bg-white py-3 pr-9 pl-5 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
            >
              <option :for={type <- Type.all()} value={type.id}>{type.name}</option>
            </select>
            <button
              type="submit"
              class="shrink-0 rounded-full border border-line bg-white px-6 py-3 font-semibold hover:bg-kitty-soft"
            >
              Create and add
            </button>
          </div>
          <p :if={@error} role="alert" class="mt-2 text-[#a3324f]">{@error}</p>
        </form>

        <form
          id="collect-project-form"
          phx-submit="project"
          phx-target={@myself}
          class="mt-6 border-t border-line pt-5"
        >
          <label for="collect-project" class="font-semibold">
            Project <span class="font-normal text-ink-soft">one per photo</span>
          </label>
          <div class="mt-2 flex gap-3">
            <input
              id="collect-project"
              type="text"
              name="project"
              value={@project}
              list="project-names"
              placeholder="None"
              autocomplete="off"
              class="min-w-0 flex-1 rounded-full border border-line bg-white px-5 py-3 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
            />
            <button
              type="submit"
              class="shrink-0 rounded-full border border-line bg-white px-6 py-3 font-semibold hover:bg-kitty-soft"
            >
              Set
            </button>
          </div>
          <p :if={@project_saved} role="status" class="mt-2 text-ink-soft">
            {if @project == "", do: "Not in a project.", else: "In “#{@project}”."}
          </p>
          <datalist id="project-names">
            <option :for={project <- @projects} value={project}></option>
          </datalist>
        </form>
      </.focus_wrap>
    </div>
    """
  end
end
