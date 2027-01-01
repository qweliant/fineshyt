defmodule OrchestratorWeb.GalleryLive do
  @moduledoc """
  Gallery grid view at `/gallery` — the multi-photo workhorse alongside
  the single-photo `OrchestratorWeb.ReviewLive`.

  Renders a paginated, filterable, sortable, optionally project-scoped
  grid of curated photos. Supports per-photo overrides (rating, score,
  match flag, tag editing, project assignment) and multi-select bulk
  operations (assign project, soft-reject, empty trash, restore).

  ## State

    * `:filter` — `:all`, `:match`, `:no_match`, `:rated`, `:unrated`,
      `:for_projects`, `:failed`, `:rejected`
    * `:sort` — `:newest`, `:preference_desc`, `:preference_asc`,
      `:rating_desc`
    * `:search` — substring filter on subject + mood
    * `:page` — current 1-indexed page
    * `:project_filter` — project name to scope to, or `nil`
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
      |> assign(:sort, :vibe_desc)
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
      |> assign(:collected?, false)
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

    {:ok, socket}
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp query_opts(socket) do
    [
      filter: socket.assigns.filter,
      sort: socket.assigns.sort,
      search: socket.assigns.search,
      page: socket.assigns.page,
      project: socket.assigns.project_filter,
      collection: socket.assigns.collection && socket.assigns.collection.id,
      kind: socket.assigns.kind,
      stars: socket.assigns.stars
    ]
  end

  defp find_collection(id) do
    case Integer.parse(id || "") do
      {id, ""} -> Collections.get(id)
      _ -> nil
    end
  end

  # Which photos on the page are in the collection being added to already.
  defp load_photos(socket) do
    socket = fetch_photos(socket)

    added =
      case socket.assigns.adding do
        %{} = collection ->
          Collections.among(collection, Enum.map(socket.assigns.photos, & &1.id))

        _ ->
          MapSet.new()
      end

    assign(socket, :added, added)
  end

  # The selection as seen on the page, not by id, so collections keep that order.
  defp selected_ids(%{assigns: %{selected: selected, photos: photos}}) do
    seen = for %{id: id} <- photos, id in selected, do: id
    seen ++ Enum.reject(selected, &(&1 in seen))
  end

  defp fetch_photos(socket) do
    opts = query_opts(socket)

    if socket.assigns.sort == :vibe_desc do
      # Vibe is computed in-memory from the tag profile. Rank the whole
      # filtered library from a lightweight {id, tags, preference_score}
      # projection (NOT full structs — avoids decoding every clip_embedding
      # blob), slice the page's ids, then load only those 60 full rows.
      profile = socket.assigns.tag_profile

      ranked =
        Photos.list_for_vibe_ranking(opts)
        |> Enum.sort_by(
          fn {_id, tags, pref} ->
            {Photos.vibe_score_for_tags(tags, profile) || -1, pref || -1}
          end,
          :desc
        )

      total = length(ranked)
      pages = max(1, ceil(total / Photos.page_size()))

      page_ids =
        ranked
        |> Enum.drop((socket.assigns.page - 1) * Photos.page_size())
        |> Enum.take(Photos.page_size())
        |> Enum.map(&elem(&1, 0))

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
    photos = Photos.list_by_ids_ordered(ids)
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

    * `"set_filter"` — `%{"filter" => name}`. Filter tab click. Resets
      `:selected` and reloads from page 1.
    * `"set_sort"` — `%{"sort" => name}`. Sort dropdown.
    * `"search"` — `%{"q" => string}`. Search box, as the user types.
    * `"narrow"` — `%{"kind" => kind, "stars" => stars}`. The two dropdowns.
    * `"clear_filters"` — reset search, dropdowns and project, keep the tab.
    * `"set_project_filter"` — `%{"project" => name}`. Project chip in
      the header (empty string clears).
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
  def handle_event("set_filter", %{"filter" => filter}, socket) do
    atom =
      case filter do
        "match" -> :match
        "no_match" -> :no_match
        "rated" -> :rated
        "unrated" -> :unrated
        "failed" -> :failed
        "rejected" -> :rejected
        "for_projects" -> :for_projects
        _ -> :all
      end

    socket = socket |> assign(:selected, MapSet.new())
    {:noreply, reload(socket, filter: atom)}
  end

  @impl Phoenix.LiveView
  def handle_event("set_sort", %{"sort" => sort}, socket) do
    atom =
      case sort do
        "vibe_desc" -> :vibe_desc
        "rating_desc" -> :rating_desc
        "preference_desc" -> :preference_desc
        "preference_asc" -> :preference_asc
        _ -> :newest
      end

    {:noreply, reload(socket, sort: atom)}
  end

  @impl Phoenix.LiveView
  def handle_event("search", %{"q" => q}, socket) do
    {:noreply, reload(socket, search: String.trim(q))}
  end

  @impl Phoenix.LiveView
  def handle_event("narrow", params, socket) do
    kind = if params["kind"] in Enum.map(@kinds, &elem(&1, 1)), do: params["kind"]
    stars = if params["stars"] in Enum.map(@star_filters, &elem(&1, 1)), do: params["stars"]
    {:noreply, reload(socket, kind: kind, stars: stars)}
  end

  @impl Phoenix.LiveView
  def handle_event("clear_filters", _params, socket) do
    {:noreply,
     reload(socket, search: "", kind: nil, stars: nil, project_filter: nil, collection: nil)}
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
  def handle_event("set_collection_filter", %{"collection" => id}, socket),
    do: {:noreply, reload(socket, collection: find_collection(id))}

  @impl Phoenix.LiveView
  def handle_event("set_project_filter", %{"project" => p}, socket) do
    project = if p == "", do: nil, else: p
    {:noreply, reload(socket, project_filter: project)}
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
     |> reload(
       filter: :all,
       sort: :newest,
       search: "",
       project_filter: nil,
       collection: nil
     )}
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
    failed = Photos.list_photos(filter: :failed, page: 1)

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
    added = Collections.add(collection, selected_ids(socket))
    photos = if added == 1, do: "1 photo", else: "#{added} photos"

    {:noreply,
     socket
     |> assign(:selected, MapSet.new())
     |> put_flash(:info, "Added #{photos} to “#{collection.name}”.")
     |> load_photos()}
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
    {:noreply, load_photos(socket)}
  end

  def handle_info({:curation_failed, _ref, _basename, _reason}, socket) do
    {:noreply, refresh_in_place(socket)}
  end

  def handle_info(:close_export, socket), do: {:noreply, assign(socket, :export_open, false)}
  def handle_info({:export_note, note}, socket), do: {:noreply, put_flash(socket, :error, note)}

  def handle_info(:collected, socket), do: {:noreply, assign(socket, :collected?, true)}

  def handle_info({:collected_in, collection}, %{assigns: %{adding: :new}} = socket),
    do: {:noreply, push_navigate(socket, to: ~p"/collections/#{collection.id}")}

  def handle_info({:collected_in, collection}, socket) do
    {:noreply,
     socket
     |> put_flash(:info, "Added to your new collection “#{collection.name}”.")
     |> assign(:collected?, true)
     |> finish_collecting()}
  end

  def handle_info(:close_collect, socket), do: {:noreply, finish_collecting(socket)}

  def handle_info(message, socket), do: {:noreply, ExportPanel.handle_message(message, socket)}

  # The selection is done with once it's in a collection, but not if the window
  # was for another photo or nothing came of it.
  defp finish_collecting(%{assigns: %{collecting: ids, collected?: collected?}} = socket) do
    used? = collected? and MapSet.equal?(MapSet.new(ids || []), socket.assigns.selected)

    socket
    |> assign(collecting: nil, collected?: false)
    |> assign(collections: Collections.list(), projects: Photos.list_projects())
    |> assign(:selected, if(used?, do: MapSet.new(), else: socket.assigns.selected))
    |> then(
      &if(collected? and &1.assigns.collection, do: load_photos(&1), else: refresh_in_place(&1))
    )
    |> assign_collections()
  end

  defp kinds, do: @kinds
  defp star_filters, do: @star_filters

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
        <div class="mb-6 flex flex-wrap items-baseline gap-3">
          <h1 class="text-4xl font-black tracking-tight">Gallery</h1>
          <span class="font-sans text-sm tabular-nums text-ink-soft">
            {@total} {if @total == 1, do: "photo", else: "photos"}
          </span>
          <div :if={@filter != :rejected} class="ml-auto flex gap-3">
            <button
              :if={!@adding}
              type="button"
              phx-click="start_adding"
              class="rounded-full border border-line bg-white px-5 py-3 font-sans text-sm font-semibold transition-colors hover:bg-kitty-soft"
            >
              + New collection
            </button>
            <button
              :if={MapSet.size(@selected) == 0 and (@collection || @project_filter not in [nil, ""])}
              type="button"
              phx-click="open_export"
              class="rounded-full bg-kitty px-6 py-3 font-sans text-sm font-semibold transition hover:brightness-95"
            >
              Export
            </button>
          </div>
        </div>

        <%!-- Search + Sort bar --%>
        <div class="mb-5 flex flex-wrap items-center gap-3">
          <form phx-change="search" phx-submit="search" class="relative min-w-64 flex-1">
            <input
              type="text"
              aria-label="Search photos"
              autocomplete="off"
              placeholder="Search descriptions, moods, tags, projects or file names"
              value={@search}
              phx-debounce="300"
              name="q"
              class="w-full rounded-full border border-line bg-white px-5 py-2.5 font-sans text-sm placeholder-ink-soft/70 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
            />
            <%= if @search != "" do %>
              <button
                type="button"
                phx-click="search"
                phx-value-q=""
                aria-label="Clear search"
                class="absolute right-3 top-1/2 -translate-y-1/2 text-gray-400 hover:text-gray-700 font-sans text-sm"
              >
                ×
              </button>
            <% end %>
          </form>
          <form phx-change="narrow" class="flex flex-wrap gap-3">
            <select
              name="kind"
              aria-label="Kind of photo"
              class={[narrow_select(), @kind && "bg-kitty-soft"]}
            >
              <option value="">Any kind</option>
              {Phoenix.HTML.Form.options_for_select(kinds(), @kind)}
            </select>
            <select
              name="stars"
              aria-label="Stars"
              class={[narrow_select(), @stars && "bg-kitty-soft"]}
            >
              <option value="">Rated or not</option>
              {Phoenix.HTML.Form.options_for_select(star_filters(), @stars)}
            </select>
          </form>
          <form phx-change="set_sort">
            <select name="sort" aria-label="Sort by" class={narrow_select()}>
              <option value="vibe_desc" selected={@sort == :vibe_desc}>Vibe ↓</option>
              <option value="newest" selected={@sort == :newest}>Newest</option>
              <option value="preference_desc" selected={@sort == :preference_desc}>
                Preference ↓
              </option>
              <option value="preference_asc" selected={@sort == :preference_asc}>Preference ↑</option>
              <option value="rating_desc" selected={@sort == :rating_desc}>Rating ↓</option>
            </select>
          </form>
          <button
            :if={
              @search != "" or @kind != nil or @stars != nil or @project_filter not in [nil, ""] or
                @collection != nil
            }
            phx-click="clear_filters"
            class="rounded-full px-4 py-2.5 font-sans text-sm font-semibold text-ink transition-colors hover:bg-kitty-soft"
          >
            Clear filters
          </button>
        </div>

        <%!-- Filter Tabs --%>
        <div class="mb-5 flex gap-1.5 overflow-x-auto pb-1">
          <%= for {label, value} <- [
          {"All", :all},
          {"For projects", :for_projects},
          {"Match", :match}, {"No match", :no_match},
          {"Bursts", ~p"/duplicates?show=bursts"},
          {"Copies", ~p"/duplicates?show=copies"},
          {"Rejected", :rejected}, {"No description", :failed}
        ] do %>
            <.link
              :if={is_binary(value)}
              navigate={value}
              class="shrink-0 whitespace-nowrap rounded-full px-4 py-2 font-sans text-sm text-ink-soft transition-colors hover:bg-kitty-soft hover:text-ink"
            >
              {label}
            </.link>
            <button
              :if={is_atom(value)}
              phx-click="set_filter"
              phx-value-filter={value}
              class={[
                "shrink-0 whitespace-nowrap rounded-full px-4 py-2 font-sans text-sm transition-colors",
                @filter == value && "bg-kitty font-semibold text-ink",
                @filter != value && "text-ink-soft hover:bg-kitty-soft hover:text-ink"
              ]}
            >
              {label}
            </button>
          <% end %>
        </div>

        <%!-- Rejected tab actions --%>
        <%= if @filter == :rejected and @total > 0 do %>
          <div class="flex items-center gap-4 mb-6 p-3 border border-red-200 bg-red-50/50">
            <p class="font-sans text-xs text-red-600 flex-1">
              {@total} photo{if @total != 1, do: "s"} in trash. Click
              <span class="font-bold">restore</span>
              to bring one back, or <span class="font-bold">empty trash</span>
              to hard-delete the files.
            </p>
            <button
              phx-click="empty_trash"
              data-confirm={"Hard-delete all #{@total} rejected photos? This removes the files from disk."}
              class="font-sans text-[10px] uppercase tracking-widest text-red-700 border border-red-300 px-3 py-1.5 hover:border-red-600 transition-colors shrink-0"
            >
              Empty Trash
            </button>
          </div>
        <% end %>

        <%!-- Failed tab actions --%>
        <%= if @filter == :failed and @total > 0 do %>
          <div class="flex items-center gap-4 mb-6 p-3 border border-red-200 bg-red-50/50">
            <p class="font-sans text-xs text-red-600 flex-1">
              {@total} photo{if @total != 1, do: "s"} couldn't be described. You can still rate them.
            </p>
            <button
              phx-click="retry_all_failed"
              data-confirm="Re-queue all #{@total} failed photos?"
              class="font-sans text-[10px] uppercase tracking-widest text-red-700 border border-red-300 px-3 py-1.5 hover:border-red-600 transition-colors shrink-0"
            >
              Retry All
            </button>
          </div>
        <% end %>

        <%!-- Project filter --%>
        <%= if @projects != [] do %>
          <div class="flex items-center gap-2 mb-6 flex-wrap">
            <span class="mr-1 shrink-0 font-sans text-sm text-ink-soft">
              Project
            </span>
            <button
              phx-click="set_project_filter"
              phx-value-project=""
              class={[
                "rounded-full px-3 py-1.5 font-sans text-xs transition-colors",
                is_nil(@project_filter) && "bg-cinna font-semibold text-ink",
                !is_nil(@project_filter) &&
                  "bg-cinna-soft text-ink hover:bg-cinna/50"
              ]}
            >
              All
            </button>
            <%= for proj <- @projects do %>
              <button
                phx-click="set_project_filter"
                phx-value-project={proj}
                class={[
                  "rounded-full px-3 py-1.5 font-sans text-xs transition-colors",
                  @project_filter == proj && "bg-cinna font-semibold text-ink",
                  @project_filter != proj &&
                    "bg-cinna-soft text-ink hover:bg-cinna/50"
                ]}
              >
                {proj}
              </button>
            <% end %>
          </div>
        <% end %>

        <div
          :if={@collections != []}
          class="mb-6 flex flex-wrap items-center gap-2"
        >
          <span class="mr-1 shrink-0 font-sans text-sm text-ink-soft">Collection</span>
          <button
            :for={{label, id} <- [{"Any", ""} | Enum.map(@collections, &{&1.name, &1.id})]}
            phx-click="set_collection_filter"
            phx-value-collection={id}
            class={[
              "rounded-full px-3 py-1.5 font-sans text-xs transition-colors",
              if((@collection && @collection.id) == if(id == "", do: nil, else: id),
                do: "bg-kitty font-semibold text-ink",
                else: "bg-kitty-soft text-ink hover:bg-kitty/50"
              )
            ]}
          >
            {label}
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

        <%= if @filter not in [:bursts, :copies] do %>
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
                <% @total == 0 -> %>
                  <Layouts.bow class="mx-auto mb-5 h-10 w-16" /> No photos yet.
                  <.link navigate={~p"/"} class="border-b border-gray-400">
                    Import some.
                  </.link>
                <% @search != "" -> %>
                  No photos match "{@search}".
                <% true -> %>
                  No photos match this filter.
              <% end %>
            </div>
          <% else %>
            <div class="grid grid-cols-2 gap-x-5 gap-y-9 md:grid-cols-3 lg:grid-cols-4">
              <%= for photo <- @photos do %>
                <% vibe = Photos.vibe_score(photo, @tag_profile) %>
                <% selected? = MapSet.member?(@selected, photo.id) %>
                <.photo_card
                  photo={photo}
                  score={vibe || photo.preference_score}
                  match={(photo.preference_score || 0) >= @match_threshold}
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
        <% end %>
        <%!-- /if @filter not in [:bursts, :copies] --%>

        <% selection? = MapSet.size(@selected) > 0 %>
        <.live_component
          module={ExportPanel}
          id="export"
          name={
            cond do
              selection? -> "Selected photos"
              @collection -> @collection.name
              true -> @project_filter || ""
            end
          }
          scope={
            cond do
              selection? -> [ids: MapSet.to_list(@selected)]
              @collection -> [collection: @collection.id]
              true -> [project: @project_filter]
            end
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
          score={Photos.vibe_score(@viewing, @tag_profile) || @viewing.preference_score}
          collections={@viewing_in}
          covered={@collecting != nil}
        />
      </div>
    </div>
    """
  end
end
