defmodule OrchestratorWeb.GalleryLive do
  @moduledoc """
  Gallery grid view at `/gallery` — the multi-photo workhorse alongside
  the single-photo `OrchestratorWeb.ReviewLive`.

  Renders a paginated, filterable, sortable, optionally project-scoped
  grid of curated photos. Supports per-photo overrides (rating, score,
  match flag, tag editing, project assignment) and multi-select bulk
  operations (assign project, soft-reject, empty trash, restore).

  ## State

    * `:filter` — `:all`, `:match` or `:no_match`, or the places `:failed` and
      `:rejected`
    * `:sort` — see `@sorts`
    * `:search` — substring filter on subject + mood
    * `:page` — current 1-indexed page
    * `:project_filter` — a project's name, `:none` for photos without one, or `nil`
    * `:library` — how many photos there are without narrowing
    * `:projects` — string list for the project chip selectors
    * `:tag_profile` — affinity map from `Photos.tag_affinity_profile/0`
    * `:selected` — `MapSet` of selected photo ids for bulk ops
    * `:photos`, `:total`, `:pages` — current page slice and pagination
      metadata, refreshed by `load_photos/1`

  ## PubSub

  Subscribes to `"photo_updates"` so the grid refreshes when the AI
  curation worker reports `:curation_complete` or `:curation_failed`.

  ## Soft-delete vs hard-delete

  The `x` keyboard shortcut and the bulk Reject button use
  `Photos.reject_photo/1` (soft, reversible). The per-photo "delete forever"
  button uses `Photos.delete_photo/1` (hard, file removed). The Rejected
  filter tab plus its Empty Trash button is the only way to hard-delete
  many photos at once.
  """

  use OrchestratorWeb, :live_view

  alias Orchestrator.{Collections, Photos}
  import OrchestratorWeb.PhotoComponents

  alias OrchestratorWeb.{CollectDialog, ExportPanel}

  # Preference score ≥ this → "✓ Match" badge. Sits just under the median
  # of 5★-rated photos (≈71) — strict enough to skew toward actual 5★s
  # while still catching the top of 4★.
  @match_threshold 70

  @kinds [
    {"Portrait", "portrait"},
    {"Family", "family"},
    {"Street", "street"},
    {"Landscape", "landscape"},
    {"Architecture", "architecture"},
    {"Still life", "still_life"},
    {"Abstract", "abstract"},
    {"Other", "other"}
  ]

  @star_filters [
    {"★ 5", "5"},
    {"★ 4 and up", "4"},
    {"★ 3 and up", "3"},
    {"★ 1–2", "low"},
    {"Any stars", "rated"},
    {"Not rated yet", "unrated"}
  ]

  @tastes [{"Matches my taste", "match"}, {"Doesn't match", "no_match"}]

  @sorts [
    {"Best match first", "preference_desc"},
    {"Worst match first", "preference_asc"},
    {"Newest first", "newest"},
    {"Most stars first", "rating_desc"},
    {"Tags I like first", "vibe_desc"}
  ]

  # These aren't part of the library, but places of their own.
  @places [:rejected, :failed]

  @doc """
  LiveView mount. Subscribes to `"photo_updates"` and primes every assign
  with empty/default values, then loads the first page.

  ## Parameters

    * `_params`, `_session` — unused.
    * `socket` — the LiveView socket.

  ## Returns

    * `{:ok, socket}` with a fully populated assigns map.
  """
  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Orchestrator.PubSub, "photo_updates")
      ExportPanel.subscribe()
    end

    socket =
      socket
      |> assign(:filter, :all)
      |> assign(:sort, :preference_desc)
      |> assign(:search, "")
      |> assign(:page, 1)
      |> assign(:project_filter, params["project"])
      |> assign(:collections, Collections.list())
      |> assign(:collection, find_collection(params["collection"]))
      # Choosing photos for a collection, or `:new` for one still to be made.
      |> assign(
        :adding,
        if(params["add_to"] == "new", do: :new, else: find_collection(params["add_to"]))
      )
      # Photos in the "Add to collection" window, and whether export is open.
      |> assign(:collecting, nil)
      |> assign(:export_open, false)
      |> assign(:kind, nil)
      |> assign(:stars, nil)
      |> assign(:viewing, nil)
      |> assign(:viewing_in, [])
      |> assign(:zoomed, false)
      |> assign(:projects, Photos.list_projects())
      |> assign(:tag_profile, Photos.tag_affinity_profile())
      |> assign(:selected, MapSet.new())
      |> assign(:match_threshold, @match_threshold)
      |> assign(:new_photos, 0)
      |> load_photos()
      |> attach_hook(:still_there, :handle_event, &still_there/3)

    {:ok, socket}
  end

  # Another window may have deleted the photo for good.
  defp still_there(event, params, socket) do
    viewing = socket.assigns.viewing

    id =
      case params do
        %{"id" => id} -> String.to_integer(id)
        %{"_id" => id} -> String.to_integer(id)
        _ when event == "viewer_key" and viewing != nil -> viewing.id
        _ -> nil
      end

    if id == nil or Photos.exists?(id) do
      {:cont, socket}
    else
      viewing = if viewing && viewing.id != id, do: viewing

      {:halt,
       socket
       |> assign(viewing: viewing, collecting: nil)
       |> update(:selected, &MapSet.delete(&1, id))
       |> load_photos()
       |> put_flash(:error, "That photo was deleted in another window.")}
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp query_opts(socket),
    do: [sort: socket.assigns.sort, page: socket.assigns.page] ++ showing(socket.assigns)

  # Everything that decides which photos are shown.
  defp showing(assigns) do
    [
      filter: assigns.filter,
      search: assigns.search,
      project: assigns.project_filter,
      collection: assigns.collection && assigns.collection.id,
      kind: assigns.kind,
      stars: assigns.stars
    ]
  end

  # What's narrowing the photos down, as `{event value, label}`.
  defp narrowed(assigns) do
    label = fn options, value ->
      Enum.find_value(options, fn {l, v} -> v == to_string(value) && l end)
    end

    [
      project:
        if(assigns.project_filter == :none, do: "Not in a project", else: assigns.project_filter),
      collection: assigns.collection && assigns.collection.name,
      kind: assigns.kind && label.(@kinds, assigns.kind),
      stars: assigns.stars && label.(@star_filters, assigns.stars),
      taste: label.(@tastes, assigns.filter),
      search: if(assigns.search != "", do: "“#{assigns.search}”")
    ]
    |> Enum.filter(fn {_, label} -> label not in [nil, ""] end)
  end

  @everything [search: "", kind: nil, stars: nil, project_filter: nil, collection: nil]

  defp find_collection(id) do
    case Integer.parse(id || "") do
      {id, ""} -> Collections.get(id)
      _ -> nil
    end
  end

  # Which photos on the page are in the collection being added to already.
  defp load_photos(socket) do
    socket = fetch_photos(socket)

    # Photos that were taken away can have been all of the last page.
    socket =
      if socket.assigns.page > socket.assigns.pages,
        do: socket |> assign(:page, socket.assigns.pages) |> fetch_photos(),
        else: socket

    added =
      case socket.assigns.adding do
        %{} = collection ->
          Collections.among(collection, Enum.map(socket.assigns.photos, & &1.id))

        _ ->
          MapSet.new()
      end

    place = if socket.assigns.filter in @places, do: socket.assigns.filter, else: :all
    assign(socket, added: added, library: Photos.count_photos(filter: place))
  end

  # The selection as seen on the page, not by id, so collections keep that order.
  defp selected_ids(%{assigns: %{selected: selected, photos: photos}}) do
    seen = for %{id: id} <- photos, id in selected, do: id
    seen ++ Enum.reject(selected, &(&1 in seen))
  end

  defp fetch_photos(socket) do
    opts = query_opts(socket)

    if socket.assigns.sort == :vibe_desc do
      # Ranked in memory from ids and tags only, without every photo's large
      # embedding. Then only the page's photos are loaded.
      ranked = Photos.rank_by_tags(opts, socket.assigns.tag_profile)
      total = length(ranked)
      pages = max(1, ceil(total / Photos.page_size()))

      page_ids =
        ranked
        |> Enum.drop((socket.assigns.page - 1) * Photos.page_size())
        |> Enum.take(Photos.page_size())

      assign(socket, photos: Photos.list_by_ids_ordered(page_ids), total: total, pages: pages)
    else
      total = Photos.count_photos(opts)
      pages = max(1, ceil(total / Photos.page_size()))
      assign(socket, photos: Photos.list_photos(opts), total: total, pages: pages)
    end
  end

  # Background updates must not move photos under the user's cursor, where the
  # next click would rate the wrong one. So refresh the photos on screen where
  # they are, and let the user ask for new ones.
  defp refresh_in_place(socket) do
    ids = Enum.map(socket.assigns.photos, & &1.id)
    rejected? = socket.assigns.filter == :rejected

    # Without ones that another window has rejected or restored.
    photos =
      ids
      |> Photos.list_by_ids_ordered()
      |> Enum.filter(&(&1.curation_status == "rejected" == rejected?))

    viewing = socket.assigns.viewing

    socket
    |> assign(:photos, photos)
    |> assign(:viewing, viewing && Enum.find(photos, viewing, &(&1.id == viewing.id)))
  end

  defp view_photo(socket, photo),
    do: socket |> assign(viewing: photo, zoomed: false) |> assign_collections()

  # The names of the collections that the photo in the viewer is in.
  defp assign_collections(%{assigns: %{viewing: photo}} = socket),
    do: assign(socket, :viewing_in, if(photo, do: Collections.names(photo.id), else: []))

  defp neighbour(%{assigns: %{photos: photos, viewing: viewing}}, step) do
    index = Enum.find_index(photos, &(&1.id == viewing.id))
    if index && index + step >= 0, do: Enum.at(photos, index + step)
  end

  # Nothing below re-sorts the grid, so photos stay where they're looked at.
  defp rate(socket, id, 0) do
    Photos.override_curation(id, %{user_rating: nil})
    after_rating(socket)
  end

  defp rate(socket, id, stars) do
    Photos.rate_photo(id, stars)
    after_rating(socket)
  end

  defp after_rating(socket) do
    trigger_preference_retrain()
    socket |> assign(:tag_profile, Photos.tag_affinity_profile()) |> refresh_in_place()
  end

  defp reject(%{assigns: %{filter: :rejected}} = socket, _id), do: socket

  defp reject(socket, id) do
    Photos.reject_photo(id)
    take_away(socket, id)
  end

  # Once it's rejected or deleted. The viewer moves on to the next one.
  defp take_away(socket, id) do
    viewing = socket.assigns.viewing

    socket =
      if viewing && viewing.id == id,
        do: view_photo(socket, neighbour(socket, 1) || neighbour(socket, -1)),
        else: socket

    socket =
      socket
      |> assign(:tag_profile, Photos.tag_affinity_profile())
      |> update(:photos, fn photos -> Enum.reject(photos, &(&1.id == id)) end)
      |> update(:total, &(&1 - 1))
      |> update(:library, &(&1 - 1))
      |> update(:selected, &MapSet.delete(&1, id))

    # Bring the next page's photos forward when this one runs out.
    if socket.assigns.photos == [] and socket.assigns.total > 0,
      do: socket |> update(:page, &max(&1 - 1, 1)) |> load_photos(),
      else: socket
  end

  defp reload(socket, overrides) do
    socket
    |> assign(overrides)
    |> assign(:page, 1)
    |> load_photos()
  end

  # Enqueue a preference-model retrain. Oban's `unique` constraint on the
  # worker collapses a burst of rating keypresses into a single retrain
  # within a 5-minute window, so calling this on every star press is cheap.
  defp trigger_preference_retrain do
    Orchestrator.Workers.PreferenceTrainWorker.new(%{trigger: "rating_change"})
    |> Oban.insert()
  end

  # ── events ────────────────────────────────────────────────────────────────

  @doc """
  Dispatch every event raised by the gallery.

  ## Filtering & sorting

    * `"narrow"` — the row of dropdowns, and the sort order.
    * `"search"` — `%{"q" => string}`. Search box, as the user types.
    * `"widen"` — `%{"what" => name}`. Drop one of what's narrowing it.
    * `"show_all"` — drop all of it.
    * `"go"` — `%{"to" => "rejected" | "failed" | "all"}`. Rejected photos and
      ones without a description are places of their own, not filters.
    * `"page"` — `%{"n" => n}`. Pagination button.

  ## Full-size viewer

    * `"open_photo"` — `%{"id" => id}`. Click on a thumbnail.
    * `"viewer_key"` — `%{"key" => key}`. Keyboard, and the viewer's buttons:
      arrows move, `1`–`5` rate, `p` pick (★5), `x` reject, `Escape` close.
    * `"toggle_zoom"` — switch between fit-to-window and full size.

  ## Per-photo actions

    * `"photo_keydown"` — `%{"id" => id, "key" => key}`. Keyboard while
      a photo card is focused: `1`–`5` rate, `0` clear, `p` pick (★5), `x`
      soft-reject, `m` select, `c` add to a collection, `Enter` open.
    * `"toggle_match"` — `%{"id" => id}`. Flip the `manual_match` boolean
      (a.k.a. "chef's pick"). Independent of the preference-driven MATCH
      badge.
    * `"rate"` — `%{"id" => id, "rating" => rating}`. Star strip click.
    * `"delete_tag"` — `%{"id" => id, "tag" => tag}`. Remove tag chip.
    * `"add_tag"` — `%{"_id" => id, "tag" => tag}`. New tag input submit.
    * `"delete_photo"` — `%{"id" => id}`. Hard delete (file removed).
    * `"restore_photo"` — `%{"id" => id}`. Reverse a soft-reject from the
      Rejected tab.

  ## Failed photo recovery

    * `"retry_photo"` — `%{"id" => id}`. Re-queue a single failed photo.
    * `"retry_all_failed"` — re-queue every photo on the Failed tab.

  ## Multi-select

    * `"toggle_select"` — `%{"id" => id}`. Checkbox click.
    * `"select_all"` — select every photo on the current page.
    * `"clear_selection"` — clear `:selected`.

  ## Bulk operations

    * `"collect"` — open the "Add to collection" window for one photo
      (`%{"id" => id}`) or the selection.
    * `"start_adding"`, `"add_selected"`, `"stop_adding"` — clicking photos to
      choose them for a collection, as `/gallery?add_to=ID` (or `new`) does.
    * `"open_export"` — export the selection, collection or project.
    * `"bulk_reject"` — soft-reject every photo in `:selected`.
    * `"empty_trash"` — hard-delete every soft-rejected photo. Only
      enabled on the Rejected tab.

  ## Returns

    * `{:noreply, socket}`
  """
  @impl Phoenix.LiveView
  def handle_event("go", %{"to" => place}, socket) do
    filter = Enum.find(@places, :all, &(to_string(&1) == place))

    {:noreply,
     socket |> assign(:selected, MapSet.new()) |> reload([filter: filter] ++ @everything)}
  end

  @impl Phoenix.LiveView
  def handle_event("search", %{"q" => q}, socket) do
    {:noreply, reload(socket, search: String.trim(q))}
  end

  @impl Phoenix.LiveView
  def handle_event("narrow", params, socket) do
    pick = fn options, name ->
      if params[name] in Enum.map(options, &elem(&1, 1)), do: params[name]
    end

    project =
      case params["project"] do
        "-" -> :none
        "=" <> name -> name
        _ -> nil
      end

    taste = if taste = pick.(@tastes, "taste"), do: String.to_existing_atom(taste), else: :all
    filter = if socket.assigns.filter in @places, do: socket.assigns.filter, else: taste

    {:noreply,
     reload(socket,
       project_filter: project,
       collection: find_collection(params["collection"]),
       kind: pick.(@kinds, "kind"),
       stars: pick.(@star_filters, "stars"),
       filter: filter,
       sort: String.to_existing_atom(pick.(@sorts, "sort") || "preference_desc")
     )}
  end

  def handle_event("widen", %{"what" => what}, socket) do
    change =
      case what do
        "project" -> [project_filter: nil]
        "collection" -> [collection: nil]
        "kind" -> [kind: nil]
        "stars" -> [stars: nil]
        "search" -> [search: ""]
        "taste" -> [filter: :all]
      end

    {:noreply, reload(socket, change)}
  end

  def handle_event("show_all", _params, %{assigns: %{filter: filter}} = socket) do
    filter = if filter in @places, do: filter, else: :all
    {:noreply, reload(socket, [filter: filter] ++ @everything)}
  end

  @impl Phoenix.LiveView
  def handle_event("open_photo", %{"id" => id}, socket) do
    id = String.to_integer(id)
    photo = Enum.find(socket.assigns.photos, &(&1.id == id))
    {:noreply, view_photo(socket, photo)}
  end

  @impl Phoenix.LiveView
  def handle_event("toggle_zoom", _params, socket) do
    {:noreply, update(socket, :zoomed, &(!&1))}
  end

  @impl Phoenix.LiveView
  def handle_event("viewer_key", %{"mod" => true}, socket), do: {:noreply, socket}

  def handle_event("viewer_key", %{"typing" => true, "key" => key}, socket) when key != "Escape",
    do: {:noreply, socket}

  # Typing in a window on top of the viewer isn't for the viewer.
  def handle_event("viewer_key", _params, %{assigns: %{collecting: [_ | _]}} = socket),
    do: {:noreply, socket}

  def handle_event("viewer_key", _params, %{assigns: %{viewing: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("viewer_key", %{"key" => key}, socket) do
    photo = socket.assigns.viewing

    socket =
      case key do
        "Escape" -> view_photo(socket, nil)
        "ArrowLeft" -> view_photo(socket, neighbour(socket, -1) || photo)
        "ArrowRight" -> view_photo(socket, neighbour(socket, 1) || photo)
        "p" -> rate(socket, photo.id, 5)
        k when k in ~w(0 1 2 3 4 5) -> rate(socket, photo.id, String.to_integer(k))
        "c" -> assign(socket, :collecting, [photo.id])
        "x" when photo.curation_status != "rejected" -> reject(socket, photo.id)
        _ -> socket
      end

    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_event("photo_keydown", %{"mod" => true}, socket), do: {:noreply, socket}

  def handle_event("photo_keydown", %{"id" => id, "key" => key}, socket) do
    case key do
      k when k in ~w(0 1 2 3 4 5) -> handle_event("rate", %{"id" => id, "rating" => k}, socket)
      "p" -> handle_event("rate", %{"id" => id, "rating" => "5"}, socket)
      "x" -> {:noreply, reject(socket, String.to_integer(id))}
      "m" -> handle_event("toggle_select", %{"id" => id}, socket)
      "c" -> handle_event("collect", %{"id" => id}, socket)
      "Enter" -> handle_event("open_photo", %{"id" => id}, socket)
      _ -> {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_event("page", %{"n" => n}, socket) do
    page = String.to_integer(n) |> max(1) |> min(socket.assigns.pages)
    {:noreply, socket |> assign(:page, page) |> load_photos()}
  end

  @impl Phoenix.LiveView
  def handle_event("toggle_match", %{"id" => id}, socket) do
    photo = Photos.get_photo!(String.to_integer(id))
    Photos.override_curation(photo.id, %{manual_match: !(photo.manual_match || false)})
    {:noreply, refresh_in_place(socket)}
  end

  @impl Phoenix.LiveView
  def handle_event("rate", %{"id" => id, "rating" => rating}, socket),
    do: {:noreply, rate(socket, String.to_integer(id), String.to_integer(rating))}

  @impl Phoenix.LiveView
  def handle_event("delete_tag", %{"id" => id, "tag" => tag}, socket) do
    Photos.delete_tag(String.to_integer(id), tag)
    {:noreply, refresh_in_place(socket)}
  end

  @impl Phoenix.LiveView
  def handle_event("add_tag", %{"_id" => id, "tag" => tag}, socket) do
    case Photos.add_tag(String.to_integer(id), tag) do
      {:ok, _} -> {:noreply, refresh_in_place(socket)}
      {:error, _} -> {:noreply, put_flash(socket, :error, "Could not add tag.")}
    end
  end

  @impl Phoenix.LiveView
  def handle_event("delete_photo", %{"id" => id}, socket) do
    id = String.to_integer(id)
    Photos.delete_photo(id)
    {:noreply, socket |> put_flash(:info, "Photo deleted from Fineshyt.") |> take_away(id)}
  end

  @impl Phoenix.LiveView
  def handle_event("show_new_photos", _params, socket) do
    {:noreply,
     socket
     |> assign(:new_photos, 0)
     |> assign(:projects, Photos.list_projects())
     |> reload([filter: :all, sort: :newest] ++ @everything)}
  end

  @impl Phoenix.LiveView
  def handle_event("retry_photo", %{"id" => id}, socket) do
    case Orchestrator.Ingest.retry(String.to_integer(id)) do
      {:ok, _photo} ->
        {:noreply, socket |> put_flash(:info, "Trying again.") |> refresh_in_place()}

      _ ->
        {:noreply, put_flash(socket, :error, "Could not retry.")}
    end
  end

  @impl Phoenix.LiveView
  def handle_event("retry_all_failed", _params, socket) do
    failed = Photos.list_for_export(filter: :failed)

    requeued = Enum.count(failed, &match?({:ok, _}, Orchestrator.Ingest.retry(&1.id)))

    {:noreply,
     socket |> put_flash(:info, "Re-queued #{requeued} failed photos.") |> load_photos()}
  end

  # ── multi-select & bulk ───────────────────────────────────────────────────

  @impl Phoenix.LiveView
  def handle_event("toggle_select", %{"id" => id}, socket) do
    id = String.to_integer(id)
    selected = socket.assigns.selected

    selected =
      if MapSet.member?(selected, id),
        do: MapSet.delete(selected, id),
        else: MapSet.put(selected, id)

    {:noreply, assign(socket, :selected, selected)}
  end

  def handle_event("select_all", _, socket) do
    ids = Enum.map(socket.assigns.photos, & &1.id) |> MapSet.new()
    {:noreply, assign(socket, :selected, MapSet.difference(ids, socket.assigns.added))}
  end

  def handle_event("clear_selection", _, socket) do
    {:noreply, assign(socket, :selected, MapSet.new())}
  end

  def handle_event("collect", %{"id" => id}, socket),
    do: {:noreply, assign(socket, :collecting, [String.to_integer(id)])}

  def handle_event("collect", _, socket) do
    ids = selected_ids(socket)
    {:noreply, assign(socket, :collecting, if(ids != [], do: ids))}
  end

  def handle_event("start_adding", _, socket) do
    {:noreply, socket |> assign(adding: :new, selected: MapSet.new()) |> load_photos()}
  end

  def handle_event("add_selected", _, %{assigns: %{adding: %{} = collection}} = socket) do
    if Collections.get(collection.id) do
      added = Collections.add(collection, selected_ids(socket))

      {:noreply,
       socket
       |> assign(:selected, MapSet.new())
       |> put_flash(:info, "Added #{photos(added)} to “#{collection.name}”.")
       |> load_photos()}
    else
      # The selection stays, to be added somewhere else.
      {:noreply,
       socket
       |> put_flash(:error, "“#{collection.name}” doesn't exist any more.")
       |> assign(adding: nil, collections: Collections.list())
       |> load_photos()}
    end
  end

  def handle_event("add_selected", params, socket), do: handle_event("collect", params, socket)

  def handle_event("stop_adding", _, socket),
    do: {:noreply, socket |> assign(adding: nil, selected: MapSet.new()) |> load_photos()}

  def handle_event("open_export", _, socket), do: {:noreply, assign(socket, :export_open, true)}

  def handle_event("bulk_take_out", _, %{assigns: %{collection: %{} = collection}} = socket) do
    Collections.remove(collection, MapSet.to_list(socket.assigns.selected))
    {:noreply, socket |> assign(:selected, MapSet.new()) |> reload([])}
  end

  def handle_event("bulk_reject", _, socket) do
    ids = MapSet.to_list(socket.assigns.selected)

    if ids == [] do
      {:noreply, socket}
    else
      {:ok, n} = Photos.bulk_reject(ids)

      {:noreply,
       socket
       |> assign(:selected, MapSet.new())
       |> put_flash(:info, "Rejected #{n} photo#{if n == 1, do: "", else: "s"}.")
       |> load_photos()}
    end
  end

  def handle_event("empty_trash", _, socket) do
    {deleted, missing} = Photos.empty_trash()

    msg =
      "Trash emptied: #{deleted} row#{if deleted == 1, do: "", else: "s"} removed" <>
        if missing > 0,
          do: " (#{missing} file#{if missing == 1, do: "", else: "s"} were already gone)",
          else: ""

    {:noreply,
     socket
     |> put_flash(:info, msg)
     |> load_photos()}
  end

  def handle_event("restore_photo", %{"id" => id}, socket) do
    case Photos.restore_photo(String.to_integer(id)) do
      {:ok, _} ->
        {:noreply, socket |> put_flash(:info, "Restored.") |> load_photos()}

      {:error, :file_missing} ->
        {:noreply, put_flash(socket, :error, "Cannot restore — file is gone from disk.")}

      _ ->
        {:noreply, socket}
    end
  end

  # ── pubsub ────────────────────────────────────────────────────────────────

  @doc """
  Handle PubSub messages from `"photo_updates"`.

  ## Messages

    * `{:photo_ready, id}` — a new photo was imported. Counted, not shown,
      until the user asks (unless the gallery is empty).
    * `{:photo_scored, id}`, `{:curation_complete, ref, metadata, basename}`,
      `{:curation_failed, ref, basename, reason}` — a photo got its score or
      description, or never will. Updates the cards without moving them.
    * Anything else — ignored.

  ## Returns

    * `{:noreply, socket}`
  """
  @impl Phoenix.LiveView
  def handle_info({:photo_ready, _id}, socket) do
    if socket.assigns.photos == [] and socket.assigns.filter == :all do
      {:noreply, load_photos(socket)}
    else
      {:noreply, update(socket, :new_photos, &(&1 + 1))}
    end
  end

  def handle_info({:photo_scored, _id}, socket), do: {:noreply, refresh_in_place(socket)}

  def handle_info({:curation_complete, _ref, _metadata, _basename}, socket) do
    {:noreply,
     socket
     |> assign(:tag_profile, Photos.tag_affinity_profile())
     |> refresh_in_place()}
  end

  def handle_info({:preference_scores_updated, _version}, socket) do
    {:noreply, refresh_in_place(socket)}
  end

  def handle_info({:curation_failed, _ref, _basename, _reason}, socket) do
    {:noreply, refresh_in_place(socket)}
  end

  def handle_info(:close_export, socket), do: {:noreply, assign(socket, :export_open, false)}
  def handle_info({:export_note, note}, socket), do: {:noreply, put_flash(socket, :error, note)}

  def handle_info({:collected, _, %{} = new}, %{assigns: %{adding: :new}} = socket),
    do: {:noreply, push_navigate(socket, to: ~p"/collections/#{new.id}")}

  def handle_info({:collected, message, _new}, %{assigns: assigns} = socket) do
    # The selection is done with, unless the window was for another photo.
    done? = MapSet.equal?(MapSet.new(assigns.collecting || []), assigns.selected)

    {:noreply,
     socket
     |> put_flash(:info, message)
     |> assign(collecting: nil, collections: Collections.list(), projects: Photos.list_projects())
     |> assign(:selected, if(done?, do: MapSet.new(), else: assigns.selected))
     |> then(&if(assigns.viewing, do: refresh_in_place(&1), else: load_photos(&1)))
     |> assign_collections()}
  end

  def handle_info(:close_collect, socket), do: {:noreply, assign(socket, :collecting, nil)}

  def handle_info(message, socket), do: {:noreply, ExportPanel.handle_message(message, socket)}

  defp kinds, do: @kinds
  defp star_filters, do: @star_filters
  defp tastes, do: @tastes
  defp sorts, do: @sorts

  defp project_value(:none), do: "-"
  defp project_value(nil), do: ""
  defp project_value(name), do: "=" <> name

  # With the one in use, even if no photo has it any more.
  defp project_options(projects, used) do
    used = if is_binary(used) and used != "", do: [used], else: []
    names = Enum.sort(Enum.uniq(projects ++ used))
    [{"Not in a project", "-"} | Enum.map(names, &{&1, "=" <> &1})]
  end

  defp title(:rejected), do: "Rejected"
  defp title(:failed), do: "No description"
  defp title(_), do: "Gallery"

  defp photos(1), do: "1 photo"
  defp photos(n), do: "#{number(n)} photos"

  defp number(n), do: n |> to_string() |> String.replace(~r/(?<=\d)(?=(\d{3})+$)/, ",")

  defp narrow_select do
    "cursor-pointer rounded-full border border-line bg-white py-2.5 pr-9 pl-5 font-sans text-sm focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
  end

  # ── render ────────────────────────────────────────────────────────────────

  @doc """
  Render the gallery grid.

  Light theme matching the FINESHYT serif aesthetic. Header carries the
  filter tabs, sort dropdown, search box, and project chip selector. The
  grid renders one card per `@photos` entry with hover overlays branching
  three ways via `cond` — failed (red), rejected (with restore + delete
  forever), or normal (with rate / project / tag controls). The bulk
  action toolbar is only visible when `MapSet.size(@selected) > 0`.

  ## Parameters

    * `assigns` — the LiveView assigns map.

  ## Returns

    * `Phoenix.LiveView.Rendered.t()`
  """
  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <div class="min-h-screen bg-paper font-serif text-ink">
      <Layouts.site_header active={:gallery} flash={@flash} />

      <div class="px-6 py-8 md:px-10">
        <% narrowed = narrowed(assigns) %>
        <% place? = @filter in [:rejected, :failed] %>
        <button
          :if={place?}
          type="button"
          phx-click="go"
          phx-value-to="all"
          class="mb-2 font-sans text-sm text-ink-soft hover:text-ink"
        >
          ← Gallery
        </button>
        <div class="mb-6 flex flex-wrap items-end gap-x-6 gap-y-4">
          <div>
            <h1 class="text-4xl font-black tracking-tight">{title(@filter)}</h1>
            <p id="showing" role="status" class="mt-1 font-sans text-sm tabular-nums text-ink-soft">
              <%= if narrowed == [] do %>
                All {photos(@library)}
              <% else %>
                Showing <b class="text-ink">{number(@total)}</b> of {photos(@library)}
              <% end %>
            </p>
          </div>
          <div class="ml-auto flex flex-wrap items-center gap-3 font-sans text-sm">
            <button
              :if={!@adding and !place?}
              type="button"
              phx-click="start_adding"
              class="rounded-full border border-line bg-white px-5 py-3 font-semibold transition-colors hover:bg-kitty-soft"
            >
              + New collection
            </button>
            <button
              :if={MapSet.size(@selected) == 0 and narrowed != [] and @total > 0 and !place?}
              type="button"
              phx-click="open_export"
              class="rounded-full bg-kitty px-6 py-3 font-semibold transition hover:brightness-95"
            >
              Export {if @total == 1, do: "this one", else: "these #{number(@total)}"}
            </button>
          </div>
        </div>

        <form
          id="search"
          phx-change="search"
          phx-submit="search"
          class="relative mb-3"
        >
          <input
            type="text"
            aria-label="Search photos"
            autocomplete="off"
            placeholder="Search descriptions, moods, tags, projects or file names"
            value={@search}
            phx-debounce="300"
            name="q"
            class="w-full rounded-full border border-line bg-white px-5 py-3 font-sans text-sm placeholder-ink-soft/70 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
          />
        </form>
        <form id="narrow" phx-change="narrow" class="mb-4 flex flex-wrap items-center gap-2">
          <select
            :for={
              {name, label, any, options, value} <- [
                {"project", "Project", "Any project", project_options(@projects, @project_filter),
                 project_value(@project_filter)},
                {"collection", "Collection", "Any collection",
                 Enum.map(@collections, &{&1.name, &1.id}), @collection && @collection.id},
                {"kind", "Kind of photo", "Any kind", kinds(), @kind},
                {"stars", "Stars", "Any rating", star_filters(), @stars},
                {"taste", "Taste", "Any match", tastes(), @filter}
              ]
            }
            :if={options != [] and !(name == "taste" and place?)}
            name={name}
            aria-label={label}
            class={[
              narrow_select(),
              Keyword.has_key?(narrowed, String.to_existing_atom(name)) &&
                "!border-kitty bg-kitty-soft font-semibold"
            ]}
          >
            <option value="">{any}</option>
            {Phoenix.HTML.Form.options_for_select(options, value)}
          </select>
          <label class="ml-auto flex items-center gap-2 font-sans text-sm text-ink-soft">
            Sort
            <select name="sort" class={[narrow_select(), "text-ink"]}>
              {Phoenix.HTML.Form.options_for_select(sorts(), @sort)}
            </select>
          </label>
        </form>

        <div
          :if={narrowed != []}
          id="narrowed"
          class="mb-5 flex flex-wrap items-center gap-2 font-sans text-sm"
        >
          <span class="text-ink-soft">Only showing</span>
          <button
            :for={{what, label} <- narrowed}
            type="button"
            phx-click="widen"
            phx-value-what={what}
            aria-label={"Stop narrowing by #{label}"}
            class="max-w-full truncate rounded-full bg-cinna-soft px-3 py-1.5 font-semibold transition-colors hover:bg-cinna/50"
          >
            {label} <span class="ml-1 text-ink-soft">×</span>
          </button>
          <button type="button" phx-click="show_all" class="px-2 py-1.5 font-semibold underline">
            Show all photos
          </button>
        </div>

        <p :if={!place?} class="mb-5 font-sans text-sm text-ink-soft">
          Tidy up:
          <.link navigate={~p"/duplicates?show=bursts"} class="underline hover:text-ink">
            Bursts
          </.link>
          ·
          <.link navigate={~p"/duplicates?show=copies"} class="underline hover:text-ink">
            Copies
          </.link>
          ·
          <button
            type="button"
            phx-click="go"
            phx-value-to="rejected"
            class="underline hover:text-ink"
          >
            Rejected
          </button>
          ·
          <button type="button" phx-click="go" phx-value-to="failed" class="underline hover:text-ink">
            No description
          </button>
        </p>

        <div
          :if={place? and @library > 0}
          class="mb-6 flex flex-wrap items-center gap-4 rounded-2xl bg-purin-soft px-5 py-4 font-sans text-sm"
        >
          <p class="flex-1 basis-64">
            {if @filter == :rejected,
              do:
                "Photos you turned down. Restore any you want back. Your original files are safe either way.",
              else: "These couldn't be described. You can still rate and sort them."}
          </p>
          <button
            :if={@filter == :rejected}
            type="button"
            phx-click="empty_trash"
            data-confirm={"Delete all #{photos(@library)} in Rejected from Fineshyt for good? This can't be undone. Your original files stay where they are."}
            class="rounded-full border border-red-300 bg-white px-5 py-2.5 text-red-700 hover:bg-red-50"
          >
            Delete all {number(@library)} for good
          </button>
          <button
            :if={@filter == :failed}
            type="button"
            phx-click="retry_all_failed"
            class="rounded-full border border-line bg-white px-5 py-2.5 hover:bg-kitty-soft"
          >
            Try all {number(@library)} again
          </button>
        </div>

        <%!-- Selection toolbar (sticky-feeling, only when there's a selection) --%>
        <div
          :if={@adding}
          id="adding"
          class="sticky top-20 z-30 mb-4 flex flex-wrap items-center gap-3 rounded-2xl bg-kitty-soft px-5 py-4 font-sans text-sm shadow-lg shadow-ink/10"
        >
          <p class="mr-auto">
            <b>{if @adding == :new, do: "New collection.", else: "Adding to “#{@adding.name}”."}</b>
            Click the photos you want. Search and filters work as usual.
          </p>
          <button
            type="button"
            phx-click="add_selected"
            disabled={MapSet.size(@selected) == 0}
            class="rounded-full bg-kitty px-6 py-2.5 font-semibold transition-colors hover:bg-[#ff9fb6] disabled:cursor-not-allowed disabled:opacity-40"
          >
            {if @adding == :new, do: "Next", else: "Add"} ({MapSet.size(@selected)})
          </button>
          <button
            type="button"
            phx-click="select_all"
            class="rounded-full border border-line bg-white px-5 py-2.5 hover:border-kitty"
          >
            Whole page
          </button>
          <.link
            :if={@adding != :new}
            navigate={~p"/collections/#{@adding.id}"}
            class="rounded-full border border-line bg-white px-5 py-2.5 hover:border-kitty"
          >
            Done
          </.link>
          <button
            :if={@adding == :new}
            type="button"
            phx-click="stop_adding"
            class="rounded-full border border-line bg-white px-5 py-2.5 hover:border-kitty"
          >
            Cancel
          </button>
        </div>

        <%= if MapSet.size(@selected) > 0 and !@adding do %>
          <div class="sticky top-20 z-30 mb-4 flex flex-col md:flex-row md:flex-wrap md:items-center gap-3 rounded-2xl border border-line bg-white p-3 shadow-lg shadow-ink/10">
            <p class="shrink-0 px-2 font-sans text-sm font-semibold text-ink">
              {MapSet.size(@selected)} selected
              <span
                :if={
                  (hidden = Enum.count(@selected, fn id -> !Enum.any?(@photos, &(&1.id == id)) end)) >
                    0
                }
                class="font-normal text-ink-soft"
              >
                ({hidden} not on this page)
              </span>
            </p>

            <button
              type="button"
              phx-click="collect"
              class="shrink-0 rounded-full bg-kitty px-4 py-1.5 font-sans text-sm font-semibold transition-colors hover:bg-[#ff9fb6]"
            >
              Add to…
            </button>
            <button
              type="button"
              phx-click="open_export"
              class="shrink-0 rounded-full px-3 py-1.5 font-sans text-sm transition-colors hover:bg-kitty-soft"
            >
              Export
            </button>

            <button
              :if={@collection}
              phx-click="bulk_take_out"
              class="shrink-0 rounded-full px-3 py-1.5 font-sans text-sm transition-colors hover:bg-kitty-soft"
            >
              Take out of “{@collection.name}”
            </button>

            <button
              phx-click="bulk_reject"
              data-confirm={"Reject #{MapSet.size(@selected)} photos? (reversible)"}
              class="rounded-full px-3 py-1.5 font-sans text-sm text-red-700 hover:bg-red-50 transition-colors shrink-0"
            >
              Reject
            </button>
            <button
              phx-click="select_all"
              class="rounded-full px-3 py-1.5 font-sans text-sm text-ink-soft hover:bg-kitty-soft hover:text-ink transition-colors shrink-0"
            >
              Select page
            </button>
            <button
              phx-click="clear_selection"
              class="rounded-full px-3 py-1.5 font-sans text-sm text-ink-soft hover:bg-kitty-soft hover:text-ink transition-colors shrink-0"
            >
              Clear
            </button>
          </div>
        <% end %>

        <%!-- Keyboard hint --%>
        <p :if={!@adding} class="mb-4 font-sans text-xs text-ink-soft">
          Click a photo to see it in full, with its tags and details.
        </p>

        <button
          :if={@new_photos > 0}
          phx-click="show_new_photos"
          class="mb-4 rounded-full bg-kitty px-5 py-2 font-sans text-sm font-semibold text-ink transition-colors hover:bg-[#ff9fb6]"
        >
          Show {@new_photos} new {if @new_photos == 1, do: "photo", else: "photos"}
        </button>

        <%!-- Gallery Grid --%>
        <%= if @photos == [] do %>
          <div class="text-center py-24 text-gray-400 font-serif italic text-xl">
            <%= cond do %>
              <% narrowed != [] -> %>
                No photos match all of that.
                <button phx-click="show_all" class="border-b border-gray-400">
                  Show all {photos(@library)}
                </button>
              <% place? -> %>
                Nothing here.
              <% true -> %>
                <Layouts.bow class="mx-auto mb-5 h-10 w-16" /> No photos yet.
                <.link navigate={~p"/"} class="border-b border-gray-400">
                  Import some.
                </.link>
            <% end %>
          </div>
        <% else %>
          <div class="grid grid-cols-2 gap-x-5 gap-y-9 md:grid-cols-3 lg:grid-cols-4">
            <%= for photo <- @photos do %>
              <% selected? = MapSet.member?(@selected, photo.id) %>
              <.photo_card
                photo={photo}
                score={photo.preference_score}
                match={photo.manual_match || (photo.preference_score || 0) >= @match_threshold}
                selected={selected?}
                choosing={@adding != nil}
                chosen_before={photo.id in @added}
              />
            <% end %>
          </div>

          <%!-- Pagination --%>
          <%= if @pages > 1 do %>
            <div class="mt-12 flex items-center justify-center gap-2 font-sans text-sm">
              <%= if @page > 1 do %>
                <button
                  phx-click="page"
                  phx-value-n={@page - 1}
                  class="rounded-full border border-line bg-white px-5 py-2 hover:bg-kitty-soft transition-colors"
                >
                  ← Prev
                </button>
              <% end %>
              <span class="px-4 py-2 text-ink-soft tabular-nums">
                {@page} / {@pages}
              </span>
              <%= if @page < @pages do %>
                <button
                  phx-click="page"
                  phx-value-n={@page + 1}
                  class="rounded-full border border-line bg-white px-5 py-2 hover:bg-kitty-soft transition-colors"
                >
                  Next →
                </button>
              <% end %>
            </div>
          <% end %>
        <% end %>

        <% selection? = MapSet.size(@selected) > 0 %>
        <.live_component
          module={ExportPanel}
          id="export"
          name={
            cond do
              selection? -> "Selected photos"
              @collection -> @collection.name
              is_binary(@project_filter) and @project_filter != "" -> @project_filter
              true -> "Gallery photos"
            end
          }
          scope={
            if selection?,
              do: [ids: selected_ids(%{assigns: assigns})],
              else: [sort: @sort] ++ showing(assigns)
          }
          collection={if selection?, do: nil, else: @collection}
          open={@export_open}
        />
        <.live_component
          :if={@collecting}
          module={CollectDialog}
          id="collect"
          photo_ids={@collecting}
        />

        <.photo_viewer
          :if={@viewing}
          photo={@viewing}
          zoomed={@zoomed}
          index={Enum.find_index(@photos, &(&1.id == @viewing.id)) || 0}
          count={length(@photos)}
          score={@viewing.preference_score}
          collections={@viewing_in}
          covered={@collecting != nil}
        />
      </div>
    </div>
    """
  end
end
