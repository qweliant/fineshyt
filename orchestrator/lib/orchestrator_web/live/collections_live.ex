defmodule OrchestratorWeb.CollectionsLive do
  @moduledoc "Collections at `/collections`, and one at `/collections/:id`."

  use OrchestratorWeb, :live_view

  import OrchestratorWeb.CollectionTools

  alias Orchestrator.{Collections, Photos}
  alias Orchestrator.Collections.{Print, Type}
  alias Orchestrator.Photos.Original
  alias OrchestratorWeb.ExportPanel

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if connected?(socket), do: ExportPanel.subscribe()
    {:ok, assign(socket, error: nil, editing: false, picked: nil, tried: MapSet.new())}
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
         picked: nil,
         error: nil,
         export_open: params["export"] == "1"
       )
       |> load_items()}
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
  def handle_event("create", params, socket) do
    case Collections.create(Map.take(params, ["name", "type"])) do
      {:ok, collection} ->
        {:noreply, push_navigate(socket, to: ~p"/collections/#{collection.id}")}

      {:error, changeset} ->
        {:noreply, assign(socket, :error, message(changeset))}
    end
  end

  def handle_event("edit", _params, socket),
    do: {:noreply, socket |> update(:editing, &(not &1)) |> assign(:error, nil)}

  def handle_event("save", params, socket) do
    case Collections.update(socket.assigns.collection, Map.take(params, ["name", "note", "type"])) do
      {:ok, collection} ->
        {:noreply,
         socket
         |> assign(
           collection: collection,
           page_title: collection.name,
           editing: false,
           picked: nil,
           error: nil
         )
         |> load_items()}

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
    {:noreply, socket |> assign(:picked, nil) |> load_items()}
  end

  def handle_event("pick", %{"id" => id}, socket) do
    item = find(socket, id)
    picked = if item && item.id != socket.assigns.picked, do: item.id
    {:noreply, assign(socket, :picked, picked)}
  end

  def handle_event("print", %{"print" => attrs}, socket) do
    %{collection: collection, picked: picked} = socket.assigns

    case Collections.set_print(collection, picked && find(socket, picked), attrs) do
      {:ok, %Collections.Collection{} = collection} ->
        {:noreply, socket |> assign(:collection, collection) |> load_items()}

      {:ok, _item} ->
        {:noreply, load_items(socket)}

      # Halfway through typing a number.
      {:error, _} ->
        {:noreply, socket}
    end
  end

  def handle_event("print", %{"size" => size}, socket),
    do: handle_event("print", %{"print" => %{"size" => size}}, socket)

  def handle_event("print_like_rest", _params, socket) do
    if item = find(socket, socket.assigns.picked), do: Collections.clear_print(item)
    {:noreply, load_items(socket)}
  end

  def handle_event("move", %{"id" => id, "step" => step}, socket) when step in ["-1", "1"] do
    Collections.move(socket.assigns.collection, String.to_integer(id), String.to_integer(step))
    {:noreply, load_items(socket)}
  end

  def handle_event("toggle_done", %{"id" => id}, socket) do
    if item = find(socket, id), do: Collections.update_item(item, %{done: !item.done})
    {:noreply, load_items(socket)}
  end

  def handle_event("caption", %{"item" => id, "caption" => caption}, socket) do
    if item = find(socket, id), do: Collections.update_item(item, %{caption: caption})
    {:noreply, load_items(socket)}
  end

  def handle_event("toggle_export", _params, socket),
    do: {:noreply, update(socket, :export_open, &(not &1))}

  @impl Phoenix.LiveView
  def handle_info(:close_export, socket), do: {:noreply, assign(socket, :export_open, false)}

  def handle_info({:collection_changed, collection}, socket),
    do: {:noreply, assign(socket, :collection, collection)}

  def handle_info({:export_note, note}, socket), do: {:noreply, put_flash(socket, :error, note)}

  def handle_info(message, socket) do
    socket = ExportPanel.handle_message(message, socket)
    found? = match?({:originals_finder, %{state: :done}}, message)
    {:noreply, if(found? && socket.assigns.collection, do: load_items(socket), else: socket)}
  end

  @impl Phoenix.LiveView
  def handle_async(:read_originals, {:ok, read}, socket) when read > 0,
    do: {:noreply, load_items(socket)}

  def handle_async(:read_originals, _, socket), do: {:noreply, socket}

  # Photos imported before this was collected, with the drive plugged in.
  defp read_originals(socket) do
    missing =
      for %{photo: %{original: nil, source_path: path} = photo} <- socket.assigns.items,
          path not in [nil, ""],
          photo.id not in socket.assigns.tried,
          do: {photo.id, path}

    if missing == [] or not connected?(socket) do
      socket
    else
      socket
      |> update(:tried, &MapSet.union(&1, MapSet.new(missing, fn {id, _} -> id end)))
      |> start_async(:read_originals, fn ->
        missing
        |> Task.async_stream(
          fn {id, path} ->
            original = File.regular?(path) && Original.read(path)
            if original, do: Photos.set_original(id, original)
            !!original
          end,
          max_concurrency: 4,
          timeout: :infinity
        )
        |> Enum.count(&(&1 == {:ok, true}))
      end)
    end
  end

  defp find(socket, id), do: Enum.find(socket.assigns.items, &("#{&1.id}" == "#{id}"))

  defp load_items(socket) do
    collection = socket.assigns.collection
    type = Type.get(collection.type)
    items = Collections.items(collection)

    # Reading each photo's shape takes a moment, so only when it's drawn framed.
    wide =
      if Type.tool?(type, :frame),
        do: for(item <- items, Collections.landscape?(item), into: MapSet.new(), do: item.id),
        else: MapSet.new()

    socket = assign(socket, type: type, items: items, wide: wide)
    if Type.tool?(type, :frame), do: read_originals(socket), else: socket
  end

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
        <div class="flex flex-wrap gap-3">
          <input
            type="text"
            name="name"
            aria-label="New collection's name"
            placeholder="New collection"
            autocomplete="off"
            maxlength="100"
            class="min-w-0 rounded-full border border-line bg-white px-5 py-3 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
          />
          <select
            name="type"
            aria-label="What it's for"
            class="rounded-full border border-line bg-white py-3 pr-9 pl-5 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
          >
            <option :for={type <- Type.all()} value={type.id}>{type.name}</option>
          </select>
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
        Make one above, or start by choosing photos in the <.link
          navigate={~p"/gallery?add_to=new"}
          class="underline"
        >gallery</.link>.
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
          <span :if={entry.collection.type != :set}>{Type.get(entry.collection.type).name} · </span>{photos(
            entry.count
          )}<span :if={entry.projects != []}>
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
          placeholder="Note (optional)"
          class="w-full rounded-2xl border border-line bg-white px-5 py-4 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
        >{@collection.note}</textarea>
        <fieldset>
          <legend class="mb-2 font-semibold">What's it for?</legend>
          <div class="grid gap-2 sm:grid-cols-2">
            <label
              :for={type <- Type.all()}
              class="flex cursor-pointer gap-3 rounded-2xl border border-line bg-white px-4 py-3 has-checked:border-kitty has-checked:bg-kitty-soft"
            >
              <input
                type="radio"
                name="type"
                value={type.id}
                checked={type.id == @collection.type}
                class="mt-0.5 accent-ink"
              />
              <span>
                <b class="block">{type.name}</b>
                <span class="text-xs text-ink-soft">{type.about}</span>
              </span>
            </label>
          </div>
        </fieldset>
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
          <b :if={@type.id != :set} class="text-ink">{@type.name} ·</b>
          {summary(assigns)} ·
          <.link navigate={~p"/gallery?collection=#{@collection.id}"} class="underline hover:text-ink">
            open in gallery
          </.link>
          ·
          <button type="button" phx-click="edit" class="underline hover:text-ink">
            edit
          </button>
        </p>
      </div>

      <div :if={@items != [] and !@editing} class="flex flex-wrap gap-3 font-sans text-sm">
        <.link
          navigate={~p"/gallery?add_to=#{@collection.id}"}
          class="rounded-full border border-line bg-white px-6 py-3 font-semibold transition-colors hover:bg-kitty-soft"
        >
          + Add photos
        </.link>
        <button
          type="button"
          phx-click="toggle_export"
          class="rounded-full bg-kitty px-6 py-3 font-semibold transition hover:brightness-95"
        >
          Export
        </button>
      </div>
    </div>

    <.live_component
      module={ExportPanel}
      id="export"
      name={@collection.name}
      scope={[collection: @collection.id]}
      collection={@collection}
      open={@export_open and @items != []}
    />

    <div :if={@items == [] and !@editing} class="py-20 text-center font-sans text-sm">
      <Layouts.bow class="mx-auto mb-5 h-10 w-16" />
      <p class="text-ink-soft">Nothing here yet.</p>
      <.link
        navigate={~p"/gallery?add_to=#{@collection.id}"}
        class="mt-5 inline-block rounded-full bg-kitty px-8 py-4 text-base font-bold transition hover:brightness-95"
      >
        + Add photos
      </.link>
    </div>

    <%= cond do %>
      <% @items == [] -> %>
      <% :frame in @type.tools -> %>
        <.framed_photos {assigns} />
      <% true -> %>
        <.plain_photos {assigns} />
    <% end %>
    """
  end

  defp summary(%{type: type, items: items} = assigns) do
    done = "#{Enum.count(items, & &1.done)} #{String.downcase(type.done)}"

    [
      photos(length(items)),
      Type.tool?(type, :checklist) && done,
      Type.tool?(type, :frame) && copies(assigns)
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  defp copies(%{items: items, collection: collection}),
    do: items |> Enum.map(&Collections.print(collection, &1).copies) |> Enum.sum() |> prints()

  defp framed_photos(assigns) do
    prints =
      Map.new(assigns.items, fn item ->
        {item.id, {Collections.print(assigns.collection, item), item.id in assigns.wide}}
      end)

    item = Enum.find(assigns.items, &(&1.id == assigns.picked))
    numbered = Enum.with_index(assigns.items, 1)

    # By size, as they're ordered and cut. On a wall their order matters more.
    groups =
      if :arrange in assigns.type.tools do
        [{nil, numbered}]
      else
        numbered
        |> Enum.group_by(fn {item, _} -> elem(prints[item.id], 0).size end)
        |> Enum.sort_by(fn {_, [{item, _} | _]} -> -Print.area(elem(prints[item.id], 0)) end)
      end

    too_large =
      Enum.count(assigns.items, fn item ->
        Print.quality(elem(prints[item.id], 0), item.photo.original) == :low
      end)

    assigns =
      assign(assigns,
        prints: prints,
        scale: scale(Map.values(prints)) * 1.0,
        item: item,
        groups: groups,
        too_large: too_large
      )

    ~H"""
    <div class="grid items-start gap-6 lg:grid-cols-[minmax(0,1fr)_21rem]">
      <div class="min-w-0 space-y-6 max-lg:order-last">
        <p :if={@too_large > 0} class="rounded-2xl bg-purin-soft px-5 py-4 font-sans text-sm">
          <b>{photos(@too_large)} won't look good this large.</b>
          Click {if @too_large == 1, do: "it", else: "them"} to see what size suits.
        </p>
        <section :for={{size, items} <- @groups} class="rounded-3xl bg-[#ece7e2] p-6 md:p-8">
          <h2 :if={size} class="mb-6 font-sans text-sm">
            <b class="text-base">{Print.size_name(size)}</b>
            <span class="ml-2 text-ink-soft">{count_prints(items, @prints)}</span>
          </h2>
          <div class="flex flex-wrap items-end justify-center gap-x-8 gap-y-10 sm:justify-start">
            <figure
              :for={{item, n} <- items}
              id={"photo-#{item.photo.id}"}
              class={if :caption in @type.tools, do: "w-80 max-w-full", else: "min-w-44 max-w-full"}
            >
              <% {print, landscape} = @prints[item.id] %>
              <button
                type="button"
                phx-click="pick"
                phx-value-id={item.id}
                aria-pressed={to_string(@picked == item.id)}
                aria-label={"Settings for #{item.photo.subject || "this photo"}"}
                class={[
                  "mx-auto block cursor-pointer rounded-sm outline-offset-6 transition hover:outline-3 hover:outline-kitty/60",
                  @picked == item.id && "outline-3 outline-kitty"
                ]}
              >
                <.framed photo={item.photo} print={print} landscape={landscape} scale={@scale} />
              </button>
              <figcaption class="mt-4 text-center font-sans text-xs">
                <.quality print={print} original={item.photo.original} />
                <span class="mt-1 block text-ink-soft">{look(print, size)}</span>
              </figcaption>
              <.controls item={item} type={@type} first={n == 1} last={n == length(@items)} />
            </figure>
          </div>
        </section>
        <p class="font-sans text-sm text-ink-soft">Sizes are to scale with each other.</p>
      </div>
      <.print_form print={Collections.print(@collection, @item)} item={@item} count={length(@items)} />
    </div>
    """
  end

  defp count_prints(items, prints),
    do:
      items
      |> Enum.map(fn {item, _} -> elem(prints[item.id], 0).copies end)
      |> Enum.sum()
      |> prints()

  defp prints(1), do: "1 print"
  defp prints(n), do: "#{n} prints"

  # What isn't in the group's heading already.
  defp look(print, heading) do
    frame =
      if print.frame == :none, do: "No frame", else: "#{Print.label(:frame, print.frame)} frame"

    [
      !heading && Print.size_name(print.size),
      Print.label(:paper, print.paper),
      frame,
      print.copies > 1 && "#{print.copies} copies"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp plain_photos(assigns) do
    ~H"""
    <div class={
      if :pages in @type.tools,
        do: "mx-auto grid max-w-4xl grid-cols-2 gap-y-10",
        else: "grid grid-cols-2 gap-x-4 gap-y-8 md:grid-cols-3 lg:grid-cols-4"
    }>
      <%!-- A book opens on a right-hand page. --%>
      <div :if={:pages in @type.tools}></div>
      <figure
        :for={{item, n} <- Enum.with_index(@items, 1)}
        id={"photo-#{item.photo.id}"}
        class={:pages in @type.tools && "border border-line bg-white p-4 md:p-6"}
      >
        <div class={[
          "relative overflow-hidden",
          if(:pages in @type.tools, do: "aspect-[4/5]", else: "aspect-square rounded-xl bg-gray-100")
        ]}>
          <img
            src={item.photo.url}
            alt={item.photo.subject || "Photo"}
            loading="lazy"
            class={[
              "h-full w-full",
              if(:pages in @type.tools, do: "object-contain", else: "object-cover"),
              :checklist in @type.tools && item.done && "opacity-40"
            ]}
          />
          <span
            :if={item.photo.user_rating && :pages not in @type.tools}
            class="absolute top-2 left-2 rounded-full bg-white/90 px-2.5 py-1 font-sans text-xs"
          >
            {String.duplicate("★", item.photo.user_rating)}
          </span>
        </div>
        <p :if={:pages in @type.tools} class="mt-2 text-center font-sans text-xs text-ink-soft">
          {n}
        </p>
        <.controls item={item} type={@type} first={n == 1} last={n == length(@items)} />
      </figure>
    </div>
    """
  end
end
