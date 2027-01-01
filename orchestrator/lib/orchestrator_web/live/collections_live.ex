defmodule OrchestratorWeb.CollectionsLive do
  @moduledoc "Collections at `/collections`, and one at `/collections/:id`."

  use OrchestratorWeb, :live_view

  alias Orchestrator.{Collections, Originals}

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if connected?(socket), do: Originals.subscribe()
    {:ok, assign(socket, export: Originals.status(), error: nil, editing: false)}
  end

  @impl Phoenix.LiveView
  def handle_params(%{"id" => id} = params, _uri, socket) do
    with {id, ""} <- Integer.parse(id), %{} = collection <- Collections.get(id) do
      {:noreply,
       socket
       |> assign(
         page_title: collection.name,
         collection: collection,
         editing: false,
         error: nil,
         export_open: params["export"] == "1"
       )
       |> load_photos()}
    else
      _ ->
        {:noreply,
         socket
         |> put_flash(:error, "That collection doesn't exist any more.")
         |> push_navigate(to: ~p"/collections")}
    end
  end

  def handle_params(_params, _uri, socket) do
    {:noreply,
     assign(socket,
       page_title: "Collections",
       collection: nil,
       collections: Collections.list_with_covers(),
       error: nil
     )}
  end

  @impl Phoenix.LiveView
  def handle_event("create", %{"name" => name}, socket) do
    case Collections.create(%{name: name}) do
      {:ok, collection} ->
        {:noreply, push_navigate(socket, to: ~p"/collections/#{collection.id}")}

      {:error, changeset} ->
        {:noreply, assign(socket, :error, message(changeset))}
    end
  end

  def handle_event("edit", _params, socket),
    do: {:noreply, socket |> update(:editing, &(not &1)) |> assign(:error, nil)}

  def handle_event("save", params, socket) do
    case Collections.update(socket.assigns.collection, Map.take(params, ["name", "note"])) do
      {:ok, collection} ->
        {:noreply,
         assign(socket,
           collection: collection,
           page_title: collection.name,
           editing: false,
           error: nil
         )}

      {:error, changeset} ->
        {:noreply, assign(socket, :error, message(changeset))}
    end
  end

  def handle_event("delete", _params, socket) do
    {:ok, collection} = Collections.delete(socket.assigns.collection)

    {:noreply,
     socket
     |> put_flash(:info, "Deleted “#{collection.name}”. Its photos are still in your library.")
     |> push_navigate(to: ~p"/collections")}
  end

  def handle_event("remove", %{"id" => id}, socket) do
    Collections.remove(socket.assigns.collection, [String.to_integer(id)])
    {:noreply, load_photos(socket)}
  end

  def handle_event("toggle_export", _params, socket),
    do: {:noreply, update(socket, :export_open, &(not &1))}

  @impl Phoenix.LiveView
  def handle_info({:originals, export}, socket), do: {:noreply, assign(socket, :export, export)}
  def handle_info(:export_started, socket), do: {:noreply, assign(socket, :export_open, false)}
  def handle_info(_, socket), do: {:noreply, socket}

  defp load_photos(socket),
    do: assign(socket, :photos, Collections.photos(socket.assigns.collection))

  defp message(%{errors: [{_, {message, _}} | _]}), do: message

  defp photos(1), do: "1 photo"
  defp photos(n), do: "#{n} photos"

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <div class="min-h-screen bg-paper font-serif text-ink">
      <Layouts.site_header active={:collections} flash={@flash} />
      <div class="px-6 py-8 md:px-10">
        <.one :if={@collection} {assigns} />
        <.all :if={!@collection} {assigns} />
      </div>
    </div>
    """
  end

  defp all(assigns) do
    ~H"""
    <div class="mb-10 flex flex-wrap items-end justify-between gap-6">
      <div class="max-w-xl">
        <h1 class="text-4xl font-black tracking-tight">Collections</h1>
        <p class="mt-2 font-sans text-sm text-ink-soft">
          Photos picked out for a reason: to print, to edit, for your portfolio. A photo can be in
          as many as you like, and stays in its project.
        </p>
      </div>
      <form id="new-collection" phx-submit="create" class="font-sans text-sm">
        <div class="flex gap-3">
          <input
            type="text"
            name="name"
            aria-label="New collection's name"
            placeholder="New collection"
            autocomplete="off"
            maxlength="100"
            class="min-w-0 rounded-full border border-line bg-white px-5 py-3 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
          />
          <button
            type="submit"
            class="rounded-full bg-kitty px-6 py-3 font-semibold transition hover:brightness-95"
          >
            Create
          </button>
        </div>
        <p :if={@error} role="alert" class="mt-2 text-[#a3324f]">{@error}</p>
      </form>
    </div>

    <div :if={@collections == []} class="py-24 text-center">
      <Layouts.bow class="mx-auto mb-5 h-10 w-16" />
      <p class="text-xl italic text-ink-soft">No collections yet.</p>
      <p class="mt-4 font-sans text-sm text-ink-soft">
        Select photos in the <.link navigate={~p"/gallery"} class="underline">gallery</.link>, then
        add them to a collection.
      </p>
    </div>

    <div class="grid grid-cols-1 gap-8 sm:grid-cols-2 lg:grid-cols-3">
      <.link
        :for={entry <- @collections}
        navigate={~p"/collections/#{entry.collection.id}"}
        class="group block"
      >
        <div class="mb-3 aspect-[4/3] overflow-hidden rounded-2xl bg-kitty-soft">
          <img
            :if={entry.cover_url}
            src={entry.cover_url}
            alt=""
            loading="lazy"
            class="h-full w-full object-cover transition-transform duration-700 group-hover:scale-105"
          />
        </div>
        <h2 class="break-words text-xl font-bold tracking-tight">{entry.collection.name}</h2>
        <p class="mt-1 font-sans text-sm text-ink-soft">
          {photos(entry.count)}<span :if={entry.projects != []}>
            from {Enum.join(entry.projects, ", ")}</span>
        </p>
      </.link>
    </div>
    """
  end

  defp one(assigns) do
    ~H"""
    <.link navigate={~p"/collections"} class="font-sans text-sm text-ink-soft hover:text-ink">
      ← All collections
    </.link>
    <div class="mt-2 mb-10 flex flex-wrap items-end justify-between gap-6">
      <form
        :if={@editing}
        id="edit-collection"
        phx-submit="save"
        class="w-full max-w-xl space-y-3 font-sans text-sm"
      >
        <input
          type="text"
          name="name"
          value={@collection.name}
          aria-label="Name"
          autocomplete="off"
          maxlength="100"
          class="w-full rounded-full border border-line bg-white px-5 py-3 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
        />
        <textarea
          name="note"
          rows="3"
          aria-label="Note"
          placeholder="What's it for? (optional)"
          class="w-full rounded-2xl border border-line bg-white px-5 py-4 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
        >{@collection.note}</textarea>
        <p :if={@error} role="alert" class="text-[#a3324f]">{@error}</p>
        <div class="flex flex-wrap gap-3">
          <button type="submit" class="rounded-full bg-kitty px-6 py-3 font-semibold">Save</button>
          <button
            type="button"
            phx-click="edit"
            class="rounded-full border border-line bg-white px-6 py-3"
          >
            Cancel
          </button>
          <button
            type="button"
            phx-click="delete"
            data-confirm={"Delete “#{@collection.name}”? Its photos stay in your library."}
            class="ml-auto rounded-full px-4 py-3 text-red-700 hover:bg-red-50"
          >
            Delete collection
          </button>
        </div>
      </form>

      <div :if={!@editing} class="max-w-2xl">
        <h1 class="break-words text-4xl font-black tracking-tight">{@collection.name}</h1>
        <p :if={@collection.note} class="mt-2 whitespace-pre-line font-sans text-sm">
          {@collection.note}
        </p>
        <p class="mt-2 font-sans text-sm text-ink-soft">
          {photos(length(@photos))} ·
          <.link navigate={~p"/gallery?collection=#{@collection.id}"} class="underline hover:text-ink">
            open in gallery
          </.link>
          ·
          <button type="button" phx-click="edit" class="underline hover:text-ink">
            edit name and note
          </button>
        </p>
      </div>

      <button
        :if={@photos != [] and !@editing}
        type="button"
        phx-click="toggle_export"
        aria-expanded={to_string(@export_open)}
        class="shrink-0 rounded-full bg-kitty px-6 py-3 font-sans text-sm font-semibold transition hover:brightness-95"
      >
        Export originals
      </button>
    </div>

    <.live_component
      module={OrchestratorWeb.ExportPanel}
      id="export"
      name={@collection.name}
      scope={[collection: @collection.id]}
      export={@export}
      open={@export_open and @photos != []}
    />

    <p :if={@photos == []} class="py-24 text-center font-sans text-sm text-ink-soft">
      Nothing here yet. Select photos in the
      <.link navigate={~p"/gallery"} class="underline">gallery</.link>
      and add them to “{@collection.name}”.
    </p>

    <div class="grid grid-cols-2 gap-4 md:grid-cols-3 lg:grid-cols-4">
      <figure
        :for={photo <- @photos}
        id={"photo-#{photo.id}"}
        class="group relative aspect-square overflow-hidden rounded-xl bg-gray-100"
      >
        <img
          src={photo.url}
          alt={photo.subject || "Photo"}
          loading="lazy"
          class="h-full w-full object-cover"
        />
        <span
          :if={photo.user_rating}
          class="absolute top-2 left-2 rounded-full bg-white/90 px-2.5 py-1 font-sans text-xs"
        >
          {String.duplicate("★", photo.user_rating)}
        </span>
        <button
          type="button"
          phx-click="remove"
          phx-value-id={photo.id}
          class="absolute top-2 right-2 rounded-full bg-white/90 px-3 py-1 font-sans text-xs opacity-0 transition-opacity focus:opacity-100 group-hover:opacity-100"
        >
          Take out
        </button>
      </figure>
    </div>
    """
  end
end
