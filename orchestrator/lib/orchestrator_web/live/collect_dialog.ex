defmodule OrchestratorWeb.CollectDialog do
  @moduledoc """
  The "Add to…" window: the collections and project of `:photo_ids`.

  Nothing is saved until Save, which does all of it at once. The page gets
  `{:collected, message, new_collection | nil}` then, and `:close_collect` if the
  window was closed instead.
  """

  use OrchestratorWeb, :live_component

  alias Orchestrator.{Collections, Photos, Repo}
  alias Orchestrator.Collections.Type

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, photo_ids: nil)}

  # The page sends the same photos again whenever it changes, which must not
  # undo what's been ticked since.
  @impl Phoenix.LiveComponent
  def update(%{photo_ids: ids}, %{assigns: %{photo_ids: ids}} = socket), do: {:ok, socket}

  def update(assigns, socket) do
    projects =
      assigns.photo_ids
      |> Photos.list_by_ids_ordered()
      |> Enum.map(&(&1.project || ""))
      |> Enum.uniq()

    {:ok,
     socket
     |> assign(assigns)
     |> assign(
       collections: Collections.list(),
       counts: Collections.counts(assigns.photo_ids),
       # Theirs too: a rejected photo can have the only one of its project.
       projects: Enum.sort(Enum.uniq(Photos.list_projects() ++ List.delete(projects, ""))),
       # The one they're all in, or :mixed.
       was_in: if(match?([_], projects), do: hd(projects), else: :mixed),
       # collection id => put them in or take them out, where that was clicked.
       changes: %{},
       form: %{
         "name" => "",
         "type" => "set",
         "project" => project_value(projects),
         "new_project" => ""
       },
       error: nil
     )}
  end

  # Values in the project list: a project's name after "=", so that it can't be
  # mistaken for one of the others.
  defp project_value([""]), do: "none"
  defp project_value([name]), do: "=" <> name
  defp project_value(_), do: "keep"

  defp all_in?(%{counts: counts, photo_ids: ids}, id), do: counts[id] == length(ids)
  defp ticked?(assigns, id), do: Map.get(assigns.changes, id, all_in?(assigns, id))

  @impl Phoenix.LiveComponent
  def handle_event("toggle", %{"id" => id}, socket) do
    id = String.to_integer(id)
    tick = not ticked?(socket.assigns, id)
    # Back to how it was is no change. With only some of them in, neither is.
    same? =
      (socket.assigns.counts[id] || 0) == if(tick, do: length(socket.assigns.photo_ids), else: 0)

    change = if same?, do: &Map.delete(&1, id), else: &Map.put(&1, id, tick)
    {:noreply, update(socket, :changes, change)}
  end

  def handle_event("change", params, socket),
    do: {:noreply, assign(socket, form: merge(socket, params), error: nil)}

  def handle_event("save", params, socket) do
    socket = assign(socket, :form, merge(socket, params))

    case Repo.transaction(fn -> save(socket.assigns) end) do
      {:ok, {new, done}} ->
        message = if done == [], do: "Nothing changed.", else: Enum.join(done, " ")
        send(self(), {:collected, message, new})
        {:noreply, socket}

      {:error, error} ->
        {:noreply, assign(socket, :error, error)}
    end
  end

  def handle_event("close", _params, socket) do
    send(self(), :close_collect)
    {:noreply, socket}
  end

  defp merge(socket, params),
    do: Map.merge(socket.assigns.form, Map.take(params, Map.keys(socket.assigns.form)))

  defp partly?(%{counts: counts, photo_ids: ids}, id), do: counts[id] not in [nil, length(ids)]

  # Returns the new collection, if any, and what happened, in words.
  defp save(%{photo_ids: ids, form: form} = assigns) do
    if form["project"] == "new" and String.trim(form["new_project"]) == "",
      do: Repo.rollback("Name the new project, or choose another.")

    new =
      if String.trim(form["name"]) != "" do
        case Collections.create(Map.take(form, ["name", "type"])) do
          {:ok, collection} -> collection
          {:error, %{errors: [{_, {message, _}} | _]}} -> Repo.rollback(message)
        end
      end

    removed = Enum.filter(assigns.collections, &(assigns.changes[&1.id] == false))
    added = Enum.filter(assigns.collections, &assigns.changes[&1.id]) ++ List.wrap(new)

    for c <- added do
      Collections.get(c.id) ||
        Repo.rollback("“#{c.name}” was deleted in the meantime. Untick it.")

      Collections.add(c, ids)
    end

    for c <- removed, do: Collections.remove(c, ids)

    project = chosen_project(form)
    move? = project != :keep and project != assigns.was_in
    if move?, do: {:ok, _} = Photos.bulk_set_project(ids, project)

    done = [
      added != [] && "Added to #{names(added)}.",
      removed != [] && "Took out of #{names(removed)}.",
      move? &&
        if(project == "", do: "Not in a project now.", else: "Now in the project “#{project}”.")
    ]

    {new, Enum.filter(done, & &1)}
  end

  defp chosen_project(%{"project" => "keep"}), do: :keep
  defp chosen_project(%{"project" => "none"}), do: ""
  defp chosen_project(%{"project" => "=" <> name}), do: name

  defp chosen_project(%{"project" => "new", "new_project" => name}) do
    case String.trim(name) do
      "" -> :keep
      name -> name
    end
  end

  defp names(collections), do: Enum.map_join(collections, ", ", &"“#{&1.name}”")

  defp dirty?(assigns) do
    project = chosen_project(assigns.form)

    assigns.changes != %{} or String.trim(assigns.form["name"]) != "" or
      project not in [:keep, assigns.was_in]
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, dirty: dirty?(assigns), many: length(assigns.photo_ids))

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
        class="mx-auto max-w-md rounded-3xl bg-paper shadow-2xl"
      >
        <form
          id="collect-form"
          phx-change="change"
          phx-submit="save"
          phx-target={@myself}
          class="flex max-h-[calc(100dvh-5rem)] flex-col"
        >
          <h2 class="px-6 pt-6 font-serif text-2xl font-black tracking-tight">
            Add {if @many == 1, do: "this photo", else: "#{@many} photos"} to…
          </h2>

          <div class="min-h-0 flex-1 overflow-y-auto px-6 py-5">
            <h3 class="font-semibold">
              Collections <span class="font-normal text-ink-soft">as many as you like</span>
            </h3>
            <ul :if={@collections != []} class="mt-2 space-y-2">
              <li :for={collection <- @collections}>
                <% on? = ticked?(assigns, collection.id) %>
                <% partly? =
                  !Map.has_key?(@changes, collection.id) and partly?(assigns, collection.id) %>
                <button
                  type="button"
                  role="checkbox"
                  phx-click="toggle"
                  phx-value-id={collection.id}
                  phx-target={@myself}
                  aria-checked={if partly?, do: "mixed", else: to_string(on?)}
                  class={[
                    "flex w-full items-center gap-3 rounded-2xl border px-4 py-3 text-left transition-colors hover:border-kitty",
                    if(on?, do: "border-kitty bg-kitty-soft", else: "border-line bg-white")
                  ]}
                >
                  <span class={[
                    "flex size-6 shrink-0 items-center justify-center rounded-md border-2 text-sm font-bold",
                    if(on? or partly?,
                      do: "border-kitty bg-kitty",
                      else: "border-ink-soft/40 bg-white"
                    )
                  ]}>
                    {cond do
                      on? -> "✓"
                      partly? -> "–"
                      true -> ""
                    end}
                  </span>
                  <span class="min-w-0 flex-1 break-words font-semibold">{collection.name}</span>
                  <span class="shrink-0 text-xs text-ink-soft">
                    {cond do
                      @changes[collection.id] == true -> "will be added"
                      @changes[collection.id] == false -> "will be taken out"
                      on? -> "already in"
                      partly? -> "#{@counts[collection.id]} of #{@many} in it"
                      collection.type != :set -> Type.get(collection.type).name
                      true -> ""
                    end}
                  </span>
                </button>
              </li>
            </ul>

            <div class="mt-2 flex flex-wrap gap-2">
              <input
                type="text"
                name="name"
                value={@form["name"]}
                aria-label="New collection's name"
                placeholder={
                  if @collections == [], do: "Name your first one", else: "+ New collection"
                }
                autocomplete="off"
                maxlength="100"
                phx-debounce="100"
                class="min-w-48 flex-1 rounded-2xl border border-line bg-white px-4 py-3 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
              />
              <select
                :if={String.trim(@form["name"]) != ""}
                name="type"
                aria-label="What it's for"
                class="rounded-2xl border border-line bg-white py-3 pr-9 pl-4 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
              >
                {Phoenix.HTML.Form.options_for_select(
                  Enum.map(Type.all(), &{&1.name, &1.id}),
                  @form["type"]
                )}
              </select>
            </div>

            <label for="collect-project" class="mt-6 block font-semibold">
              Project <span class="font-normal text-ink-soft">one per photo</span>
            </label>
            <select
              id="collect-project"
              name="project"
              class="mt-2 w-full rounded-2xl border border-line bg-white py-3 pr-9 pl-4 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
            >
              {Phoenix.HTML.Form.options_for_select(
                if(@was_in == :mixed, do: [{"Leave each where it is", "keep"}], else: []) ++
                  [{"No project", "none"}] ++
                  Enum.map(@projects, &{&1, "=" <> &1}) ++ [{"New project…", "new"}],
                @form["project"]
              )}
            </select>
            <input
              :if={@form["project"] == "new"}
              type="text"
              name="new_project"
              value={@form["new_project"]}
              aria-label="New project's name"
              placeholder="New project's name"
              autocomplete="off"
              phx-debounce="100"
              phx-mounted={JS.focus()}
              class="mt-2 w-full rounded-2xl border border-line bg-white px-4 py-3 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
            />
          </div>

          <div class="flex flex-wrap items-center gap-3 border-t border-line px-6 py-4">
            <p :if={@error} role="alert" class="w-full text-[#a3324f]">{@error}</p>
            <button
              type="submit"
              class="rounded-full bg-kitty px-8 py-3 font-bold transition hover:brightness-95 phx-submit-loading:opacity-50"
            >
              Save
            </button>
            <button
              type="button"
              phx-click="close"
              phx-target={@myself}
              class="rounded-full border border-line bg-white px-6 py-3 hover:bg-kitty-soft"
            >
              Cancel
            </button>
            <span class="text-ink-soft">
              {if @dirty, do: "Not saved yet", else: "No changes yet"}
            </span>
          </div>
        </form>
      </.focus_wrap>
    </div>
    """
  end
end
