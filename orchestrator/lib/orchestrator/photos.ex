defmodule Orchestrator.Photos do
  @moduledoc """
  Context for photo records: ingestion, querying, curation state, ratings,
  projects, and the vibe-score machinery used by the loupe view.

  All photo mutations flow through this module so that LiveViews and Oban
  workers share a single source of truth for queue ordering, soft-delete
  semantics, and project assignment.

  ## Lifecycle vocabulary

    * `"pending"`  — in the gallery and rateable; description still to come
    * `"complete"` — described by the AI worker
    * `"failed"`   — still in the gallery and rateable, but describing it
      failed; row carries `failure_reason` and can be retried
    * `"rejected"` — soft-deleted via the cull workflow; file still on disk

  See `Orchestrator.Photos.Photo` for the schema layout.

  ## Function groups

    * **Ingest / lookup** — `create_photo/1`, `describe_photo/2`,
      `mark_undescribed/2`, `fail_pending/1`, `retry_failed/1`,
      `existing_stems/1`, `get_photo!/1`, `get_by_file_path/1`,
      `imported_from?/1`
    * **Listing / pagination** — `list_photos/1`, `count_photos/1`,
      `page_size/0`, `list_projects/0`, `list_projects_with_covers/0`,
      `list_approved/0`
    * **Mutation** — `rate_photo/2`, `set_project/2`, `override_curation/2`,
      `add_tag/2`, `delete_tag/2`
    * **Soft-delete lifecycle** — `delete_photo/1` (hard), `reject_photo/1`
      (soft), `restore_photo/1`, `empty_trash/0`
    * **Bulk** — `bulk_set_project/2`, `bulk_reject/1`
    * **Cull / rate workflow** — `cull_queue_ids/0`, `rate_queue_ids/0`,
      `count_pending_cull/0`, `count_rated/0`, `count_rejected/0`
    * **Vibe scoring** — `tag_affinity_profile/0`, `vibe_score/2`
  """

  import Ecto.Query
  alias Orchestrator.Repo
  alias Orchestrator.Photos.Photo

  # Preference score ≥ this → "✓ Match" (see GalleryLive). Sits just under
  # the median of 5★-rated photos (≈71), so matches skew to the top of 4★
  # and most of 5★.
  @match_threshold 70

  # Statuses of photos the user can see, rate and score. Only export insists
  # on "complete", because it publishes the description.
  @usable ~w(pending complete failed)

  @not_described "Not described yet."

  @doc """
  Preference-score threshold (0–100) at which a photo is considered a MATCH.

  Kept here so the context, LiveViews, and the export task all agree.
  """
  def match_threshold, do: @match_threshold

  @doc """
  Insert a new photo row from a free-form attribute map.

  Used directly by the AI curation worker when committing a successful
  curation. Goes through `Photo.changeset/2` so all validations apply.

  ## Parameters

    * `attrs` — map of photo attributes; `:file_path` is required.

  ## Returns

    * `{:ok, %Photo{}}` on success.
    * `{:error, %Ecto.Changeset{}}` on validation or constraint failure.

  ## Examples

      Orchestrator.Photos.create_photo(%{
        file_path: "/uploads/a.jpg",
        url: "/uploads/a.jpg",
        source: "local"
      })
  """
  def create_photo(attrs) do
    %Photo{}
    |> Photo.changeset(attrs)
    |> Repo.insert()
  end

  @page_size 60

  @doc """
  Fetch a paginated, filtered, sorted, optionally project-scoped page of
  photos for the gallery.

  ## Parameters

    * `opts` — keyword list:
      * `:page` — 1-indexed page number (default `1`)
      * `:filter` — one of `:all`, `:match`, `:no_match`, `:rated`,
        `:unrated`, `:for_projects`, `:failed`, `:rejected` (default `:all`).
        `:match` and `:no_match` key off `preference_score` plus the
        `manual_match` override.
      * `:sort` — one of `:newest`, `:preference_desc`, `:preference_asc`,
        `:rating_desc` (default `:newest`)
      * `:search` — every word must start a word in the description, mood,
        tags, kind or project, or in the file name
      * `:kind` — restrict to one `content_type`
      * `:stars` — `"5"`, `"4"`, `"3"` (that many or more), `"low"` (1–2),
        `"rated"` or `"unrated"`
      * `:project` — restrict to photos with this project name
      * `:collection` — restrict to photos in the collection with this id

  ## Returns

    * `[%Photo{}]` — at most `page_size/0` rows.

  ## Examples

      Orchestrator.Photos.list_photos(filter: :for_projects, sort: :rating_desc)
  """
  def list_photos(opts \\ []) do
    page = Keyword.get(opts, :page, 1)
    filter = Keyword.get(opts, :filter, :all)
    sort = Keyword.get(opts, :sort, :newest)

    base_query(filter)
    |> apply_filter(filter)
    |> narrow(opts)
    |> apply_sort(sort)
    |> paginate(page)
    |> Repo.all()
  end

  @doc """
  Count photos matching the same filter/search/project criteria as
  `list_photos/1`.

  Used by the gallery to compute the total page count for pagination.

  ## Parameters

    * `opts` — same shape as `list_photos/1` minus `:page` and `:sort`.

  ## Returns

    * `non_neg_integer()`

  ## Examples

      Orchestrator.Photos.count_photos(filter: :rejected)
  """
  def count_photos(opts \\ []) do
    filter = Keyword.get(opts, :filter, :all)

    base_query(filter)
    |> apply_filter(filter)
    |> narrow(opts)
    |> Repo.aggregate(:count)
  end

  @doc """
  What `Orchestrator.Originals` needs of every photo that isn't rejected. Takes
  what `list_photos/1` does to narrow them, `:ids`, and `:at_least` a number of
  stars. In the order of the ids, the collection, or else `:sort`.
  """
  def list_for_export(opts) do
    filter = opts[:filter] || :all

    photos =
      base_query(filter)
      |> apply_filter(filter)
      |> narrow(opts)
      |> then(&if(opts[:sort], do: apply_sort(&1, opts[:sort]), else: order_by(&1, [p], p.id)))
      |> select([p], struct(p, [:id, :source_path, :file_path]))
      |> Repo.all()

    cond do
      opts[:ids] -> in_order(photos, opts[:ids])
      opts[:collection] -> in_order(photos, collection_order(opts[:collection]))
      opts[:sort] == :vibe_desc -> in_order(photos, rank_by_tags(opts, tag_affinity_profile()))
      true -> photos
    end
  end

  defp in_order(photos, ids) do
    places = ids |> Enum.with_index() |> Map.new()
    Enum.sort_by(photos, &places[&1.id])
  end

  defp collection_order(id) do
    Repo.all(
      from m in "collection_photos",
        where: m.collection_id == ^id,
        order_by: [m.position, m.id],
        select: m.photo_id
    )
  end

  @doc "Ids of the photos that `list_photos/1` would narrow to, the best liked tags first."
  def rank_by_tags(opts, profile) do
    list_for_vibe_ranking(opts)
    |> Enum.sort_by(
      fn {_id, tags, pref} -> {vibe_score_for_tags(tags, profile) || -1, pref || -1} end,
      :desc
    )
    |> Enum.map(&elem(&1, 0))
  end

  @doc """
  Lightweight projection of the filtered photo set for vibe ranking.

  Returns `{id, suggested_tags, preference_score}` tuples only — crucially NOT
  full `%Photo{}` structs, so the whole library can be ranked by `vibe_score`
  without loading + decoding every `clip_embedding` blob on each gallery
  render. The gallery sorts these, slices the page, then loads the 60 full
  rows via `list_by_ids_ordered/1`.

  Accepts the same filtering opts as `list_photos/1`.
  """
  def list_for_vibe_ranking(opts \\ []) do
    filter = Keyword.get(opts, :filter, :all)

    base_query(filter)
    |> apply_filter(filter)
    |> narrow(opts)
    |> order_by([p], desc: p.id)
    |> select([p], {p.id, p.suggested_tags, p.preference_score})
    |> Repo.all()
  end

  @doc """
  Load full photos for the given ids, returned in the same order as `ids`.

  Used after vibe ranking selects the page's ids, so the displayed order is
  preserved. Missing ids are dropped.
  """
  def list_by_ids_ordered(ids) do
    by_id =
      from(p in Photo, where: p.id in ^ids)
      |> Repo.all()
      |> Map.new(&{&1.id, &1})

    ids
    |> Enum.map(&Map.get(by_id, &1))
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Return the gallery page size constant.

  Centralized so the LiveView and the context agree on the slice width.

  ## Returns

    * `pos_integer()` — currently `60`.

  ## Examples

      iex> Orchestrator.Photos.page_size()
      60
  """
  def page_size, do: @page_size

  @doc "Statuses of photos to show: everything but rejected ones."
  def usable_statuses, do: @usable

  defp base_query(:failed), do: from(p in Photo, where: p.curation_status == "failed")
  defp base_query(:rejected), do: from(p in Photo, where: p.curation_status == "rejected")

  defp base_query(_),
    do: from(p in Photo, where: p.curation_status in @usable)

  defp apply_filter(q, :all), do: q
  defp apply_filter(q, :failed), do: q
  defp apply_filter(q, :rejected), do: q

  defp apply_filter(q, :match),
    do: where(q, [p], p.manual_match == true or p.preference_score >= ^@match_threshold)

  defp apply_filter(q, :no_match),
    do:
      where(
        q,
        [p],
        (p.manual_match == false or is_nil(p.manual_match)) and
          (p.preference_score < ^@match_threshold or is_nil(p.preference_score))
      )

  defp apply_filter(q, :rated), do: where(q, [p], not is_nil(p.user_rating))
  defp apply_filter(q, :unrated), do: where(q, [p], is_nil(p.user_rating))

  defp apply_filter(q, :for_projects),
    do:
      where(
        q,
        [p],
        not is_nil(p.user_rating) and p.user_rating >= 4 and
          (is_nil(p.project) or p.project == "")
      )

  defp apply_filter(q, _), do: q

  defp narrow(q, opts) do
    q
    |> apply_project_filter(opts[:project])
    |> apply_collection(opts[:collection])
    |> apply_ids(opts[:ids])
    |> apply_kind(opts[:kind])
    |> apply_stars(opts[:stars])
    |> apply_stars(opts[:at_least])
    |> apply_search(opts[:search] || "")
  end

  defp apply_ids(q, nil), do: q
  defp apply_ids(q, ids), do: where(q, [p], p.id in ^ids)

  defp apply_collection(q, nil), do: q

  defp apply_collection(q, id) do
    members = from m in "collection_photos", where: m.collection_id == ^id, select: m.photo_id
    where(q, [p], p.id in subquery(members))
  end

  defp apply_kind(q, nil), do: q
  defp apply_kind(q, kind), do: where(q, [p], p.content_type == ^kind)

  defp apply_stars(q, nil), do: q
  defp apply_stars(q, "rated"), do: apply_filter(q, :rated)
  defp apply_stars(q, "unrated"), do: apply_filter(q, :unrated)
  defp apply_stars(q, "low"), do: where(q, [p], p.user_rating in [1, 2])
  defp apply_stars(q, n), do: where(q, [p], p.user_rating >= ^String.to_integer(n))

  defp apply_project_filter(q, nil), do: q
  defp apply_project_filter(q, ""), do: q

  defp apply_project_filter(q, :none),
    do: where(q, [p], is_nil(p.project) or p.project == "")

  defp apply_project_filter(q, p), do: where(q, [photo], photo.project == ^p)

  @doc """
  Return all distinct project names assigned to non-rejected photos, sorted
  alphabetically.

  Used to populate the project chip selectors in both the gallery and the
  loupe view's side panel.

  ## Returns

    * `[String.t()]` — distinct, non-empty project names.

  ## Examples

      Orchestrator.Photos.list_projects()
      # => ["family-2026", "wabi-sabi"]
  """
  def list_projects do
    Repo.all(
      from p in Photo,
        where: not is_nil(p.project) and p.project != "" and p.curation_status != "rejected",
        select: p.project,
        distinct: true,
        order_by: p.project
    )
  end

  # Every word has to match, in any order and any field. Matching from the
  # start of a word keeps "cat" from finding "location".
  defp apply_search(q, search) do
    words = search |> String.downcase() |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
    # Only punctuation finds nothing, rather than everything.
    q = if words == [] and String.trim(search) != "", do: where(q, false), else: q

    Enum.reduce(words, q, fn word, q ->
      starts_word = "% #{singular(word)}%"

      # "7523" should find DSC7523, where the number doesn't start a word.
      in_name = if word =~ ~r/\d/, do: "%#{word}%", else: starts_word

      where(
        q,
        [p],
        fragment(
          """
          replace(replace(replace(replace(
            ' ' || coalesce(?, '') || ' ' || coalesce(?, '') || ' ' || coalesce(?, '') ||
            ' ' || coalesce(?, '') || ' ' || coalesce(?, ''),
            '"', ' '), '-', ' '), '_', ' '), '(', ' ') LIKE ?
          """,
          p.subject,
          p.artistic_mood,
          p.suggested_tags,
          p.content_type,
          p.project,
          ^starts_word
        ) or
          fragment(
            "replace(replace(replace(coalesce(?, ''), '/', ' '), '-', ' '), '_', ' ') LIKE ?",
            p.url,
            ^in_name
          )
      )
    end)
  end

  # Enough English to let "flowers" find "flower"; the reverse already works.
  defp singular(word) do
    cond do
      String.length(word) < 4 or String.ends_with?(word, "ss") -> word
      String.ends_with?(word, "ies") -> String.replace_suffix(word, "ies", "")
      true -> String.replace_suffix(word, "s", "")
    end
  end

  # By id in the end, or photos that tie could be on two pages, or none.
  defp apply_sort(q, :newest), do: order_by(q, [p], desc: p.inserted_at, desc: p.id)

  defp apply_sort(q, :rating_desc),
    do: order_by(q, [p], desc_nulls_last: p.user_rating, desc: p.inserted_at, desc: p.id)

  defp apply_sort(q, :preference_desc),
    do: order_by(q, [p], desc_nulls_last: p.preference_score, desc: p.inserted_at, desc: p.id)

  defp apply_sort(q, :preference_asc),
    do: order_by(q, [p], asc_nulls_last: p.preference_score, desc: p.inserted_at, desc: p.id)

  defp apply_sort(q, _), do: order_by(q, [p], desc: p.inserted_at, desc: p.id)

  defp paginate(q, :all), do: q

  defp paginate(q, page) do
    offset = (page - 1) * @page_size
    q |> limit(@page_size) |> offset(^offset)
  end

  @doc """
  Return the subset of given filename stems that already exist in the DB.

  Used to deduplicate local ingest batches where the on-disk source files
  may be RAW (e.g. `.NEF`) while the stored records have `.jpg` extensions
  — matching by stem only avoids re-converting and re-curating photos
  we've already processed.

  Includes photos whose description failed: they are in the library already
  and are retried in place, so importing them again would duplicate them.

  ## Parameters

    * `stems` — list of filename stems (no extension).

  ## Returns

    * `MapSet.t(String.t())` — stems that already exist.
  """
  def existing_stems(stems) do
    # SQLite has no regexp_replace/ANY, so derive the stem in Elixir. The
    # photo set is small (single-user, ~tens of thousands of
    # rows), so pulling file_paths and filtering in memory is fine.
    #
    # We compare against `normalize_stem/1` (extension + copy-suffix strip)
    # rather than plain `rootname`, so an incoming `IMG_001` collides with a
    # stored `IMG_001 copy.jpg`. The caller (LocalBatchImportWorker) should
    # pass *normalized* stems too, so `IMG_001 copy.NEF` on disk collides
    # with the already-ingested `IMG_001.jpg`.
    wanted = MapSet.new(stems)

    Repo.all(from p in Photo, select: p.file_path)
    |> Enum.map(&normalize_stem/1)
    |> Enum.filter(&MapSet.member?(wanted, &1))
    |> MapSet.new()
  end

  @doc """
  Fetch a photo by primary key, raising if it does not exist.

  ## Parameters

    * `id` — integer primary key.

  ## Returns

    * `%Photo{}` on success.

  ## Raises

    * `Ecto.NoResultsError` if the photo does not exist.
  """
  def get_photo!(id), do: Repo.get!(Photo, id)

  @doc "Whether the photo is still there. Emptying Rejected deletes them for good."
  def exists?(id), do: Repo.exists?(from p in Photo, where: p.id == ^id)

  @doc """
  Set the user's 1–5 star rating on a photo.

  ## Parameters

    * `id` — photo primary key.
    * `rating` — integer in `1..5`.

  ## Returns

    * `{:ok, %Photo{}}` on success.
    * `{:error, %Ecto.Changeset{}}` if validation fails (e.g. rating out of range).

  ## Examples

      Orchestrator.Photos.rate_photo(42, 5)
  """
  def rate_photo(id, rating) do
    get_photo!(id)
    |> Photo.changeset(%{user_rating: rating})
    |> Repo.update()
  end

  @doc """
  Assign a single photo to a named project.

  Empty string clears the project. For batch assignment, prefer
  `bulk_set_project/2`.

  ## Parameters

    * `id` — photo primary key.
    * `project` — project name string (or `""` to clear).

  ## Returns

    * `{:ok, %Photo{}}` on success.
    * `{:error, %Ecto.Changeset{}}` on validation failure.

  ## Examples

      Orchestrator.Photos.set_project(42, "wabi-sabi")
  """
  def set_project(id, project) do
    get_photo!(id)
    |> Photo.changeset(%{project: project})
    |> Repo.update()
  end

  @doc """
  Update arbitrary curation fields on a photo.

  Used by gallery overrides — flipping `manual_match`, changing `subject`,
  etc. Whatever the changeset accepts.

  ## Parameters

    * `id` — photo primary key.
    * `attrs` — map of fields to cast.

  ## Returns

    * `{:ok, %Photo{}}` | `{:error, %Ecto.Changeset{}}`

  ## Examples

      Orchestrator.Photos.override_curation(42, %{manual_match: true})
  """
  def override_curation(id, attrs) do
    get_photo!(id)
    |> Photo.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Return every photo that has both a star rating and a CLIP embedding.

  This is the training set for the preference model: the
  `PreferenceTrainWorker` ships these to the AI worker's
  `/api/v1/preference/train` endpoint, which fits a Ridge regression on
  `{embedding → rating}`. Rejected photos are excluded from the signal.

  ## Returns

    * `[{id, clip_embedding, user_rating}]` — a list of tuples, where
      `clip_embedding` is already a plain list of floats (via the
      `Orchestrator.Embedding` Ecto type) ready to marshal into JSON.
  """
  def list_rated_with_embeddings do
    Repo.all(
      from p in Photo,
        where:
          not is_nil(p.user_rating) and not is_nil(p.clip_embedding) and
            p.curation_status in @usable,
        select: {p.id, p.clip_embedding, p.user_rating}
    )
  end

  @doc """
  Return photos whose `preference_score` is stale relative to the current
  model version.

  A row is stale when it has an embedding but either has never been scored
  (`preference_model_version IS NULL`) or was scored by an older model.
  Used by the `PreferenceTrainWorker` to backfill after each retrain.

  ## Parameters

    * `current_version` — the latest model version integer; rows at or
      above this version are considered fresh.
    * `limit` — maximum number of rows to return (default 500, matches
      the backfill batch size).

  ## Returns

    * `[{id, clip_embedding}]`
  """
  def list_photos_needing_preference_score(current_version, limit \\ 500) do
    Repo.all(
      from p in Photo,
        where:
          not is_nil(p.clip_embedding) and p.curation_status in @usable and
            (is_nil(p.preference_model_version) or p.preference_model_version < ^current_version),
        select: {p.id, p.clip_embedding},
        limit: ^limit
    )
  end

  @doc """
  Batch-update `preference_score` + `preference_model_version` on many photos
  in a single transaction.

  Deliberately narrower than `override_curation/2` because the
  `PreferenceTrainWorker` runs this in tight loops over hundreds of rows and
  each call only touches two columns. Uses `update_all/3` keyed by id.

  ## Parameters

    * `updates` — list of `{id, score, version}` tuples.

  ## Returns

    * `:ok` — always. Errors bubble up as Ecto exceptions.
  """
  def update_preference_scores(updates) when is_list(updates) do
    Repo.transaction(fn ->
      Enum.each(updates, fn {id, score, version} ->
        from(p in Photo, where: p.id == ^id)
        |> Repo.update_all(set: [preference_score: score, preference_model_version: version])
      end)
    end)

    :ok
  end

  @doc """
  IDs of photos that still need a CLIP embedding.

  Used by the `fineshyt.embed_backfill` mix task to enqueue one
  `EmbeddingWorker` per row after the initial migration lands.

  ## Returns

    * `[integer]` — every usable photo id with `clip_embedding IS NULL`.
  """
  def list_photos_needing_embedding do
    Repo.all(
      from p in Photo,
        where: is_nil(p.clip_embedding) and p.curation_status in @usable,
        select: p.id,
        order_by: [asc: p.id]
    )
  end

  @doc """
  Return `{id, file_path}` for every usable photo missing quality scores.
  Used by the quality backfill task.
  """
  def list_photos_needing_quality_scores do
    Repo.all(
      from p in Photo,
        where: is_nil(p.technical_score) and p.curation_status in @usable,
        select: {p.id, p.file_path},
        order_by: [asc: p.id]
    )
  end

  @doc """
  Return `{id, file_path}` for every usable photo that still has
  `captured_at IS NULL`. Used by the EXIF backfill task.
  """
  def list_photos_needing_captured_at do
    Repo.all(
      from p in Photo,
        where: is_nil(p.captured_at) and p.curation_status in @usable,
        select: {p.id, p.file_path},
        order_by: [asc: p.id]
    )
  end

  # ── Burst detection ────────────────────────────────────────────────────────

  @doc """
  Return every usable photo that has a CLIP embedding, suitable for
  burst detection. Result shape matches the Python worker's expected input.

  Photos already grouped as filename copies (`dup_group IS NOT NULL`) are
  excluded — they share their stem and are visually near-identical, so the
  burst detector would otherwise surface them as 2-photo bursts even
  though they belong under the Copies tab. Copies take precedence; if you
  want copies to also be considered for burst grouping, clear their
  `dup_group` first.

  ## Returns

    * `[{id, clip_embedding, sharpness_score, captured_at}]`
  """
  def list_photos_for_burst_detection do
    Repo.all(
      from p in Photo,
        where:
          not is_nil(p.clip_embedding) and p.curation_status in @usable and
            is_nil(p.dup_group),
        select: {p.id, p.clip_embedding, p.sharpness_score, p.captured_at}
    )
  end

  @doc """
  Write burst group assignments to the photos table.

  Clears old groups first (sets all `burst_group` to NULL) then writes the
  new assignments. Each entry in `assignments` is `{photo_id, group_id}`.

  ## Parameters

    * `assignments` — list of `{photo_id, group_id}` tuples.

  ## Returns

    * `:ok`
  """
  def assign_burst_groups(assignments) when is_list(assignments) do
    Repo.transaction(fn ->
      # Clear previous burst assignments
      from(p in Photo, where: not is_nil(p.burst_group))
      |> Repo.update_all(set: [burst_group: nil])

      Enum.each(assignments, fn {id, group_id} ->
        from(p in Photo, where: p.id == ^id)
        |> Repo.update_all(set: [burst_group: group_id])
      end)
    end)

    :ok
  end

  # Everything but the embedding: decoding thousands of those is slow.
  @group_fields Photo.__schema__(:fields) -- [:clip_embedding]

  @doc """
  Return burst groups for `/duplicates` — each group is a list of photos,
  ordered so the sharpest frame comes first.

  ## Returns

    * `[{group_id, [%Photo{}, ...]}]` — list of `{group_id, photos}` tuples,
      sorted by group_id. Within each group, photos are ordered by sharpness,
      then exposure, preference and technical score, highest first.
  """
  def list_burst_groups do
    photos =
      Repo.all(
        from p in Photo,
          where: not is_nil(p.burst_group) and p.curation_status in @usable,
          order_by: [
            asc: p.burst_group,
            desc: p.sharpness_score,
            desc: p.exposure_score,
            desc: p.preference_score,
            desc: p.technical_score
          ],
          select: struct(p, ^@group_fields)
      )

    photos
    |> Enum.group_by(& &1.burst_group)
    # Singleton groups are "resolved" — the user has already kept one and
    # rejected the rest (or all but one was rejected outside this UI). Drop
    # them so the survey list only shows groups that still need a decision.
    |> Enum.filter(fn {_id, members} -> length(members) > 1 end)
    |> Enum.sort_by(fn {group_id, _} -> group_id end)
  end

  @doc """
  Take photos out of their burst (`:burst_group`) or set of copies
  (`:dup_group`), because that group has been decided. The photos stay.
  """
  def ungroup(field, ids) when field in [:burst_group, :dup_group] do
    Repo.update_all(from(p in Photo, where: p.id in ^ids), set: [{field, nil}])
    :ok
  end

  @doc """
  Undo a decision about groups: put the photos in `groups` (group id => photo
  ids) back in them, and restore the `rejected` ones.

  Returns how many of `rejected` couldn't be restored because they were deleted
  since.
  """
  def undo_groups(field, groups, rejected) when field in [:burst_group, :dup_group] do
    {:ok, missing} =
      Repo.transaction(fn ->
        for {group_id, ids} <- groups do
          Repo.update_all(from(p in Photo, where: p.id in ^ids), set: [{field, group_id}])
        end

        # A row is gone once the trash is emptied, which restore_photo/1 can't take.
        rejected_query =
          from p in Photo, where: p.id in ^rejected and p.curation_status == "rejected"

        Enum.each(Repo.all(from p in rejected_query, select: p.id), &restore_photo/1)

        usable = from p in Photo, where: p.id in ^rejected and p.curation_status in @usable
        length(rejected) - Repo.aggregate(usable, :count)
      end)

    missing
  end

  @doc """
  Normalize a basename's stem for filename-copy dedup.

  Strips the file extension and any macOS-style copy suffix from the result.
  Designed to collapse `"IMG_001.jpg"`, `"IMG_001 copy.jpg"`,
  `"IMG_001 copy 2.jpg"`, `"IMG_001 (1).jpg"` to the same canonical `"IMG_001"`.

  Used by both `existing_stems/1` (to skip ingesting copies of already-present
  photos) and `detect_and_assign_dup_groups/0` (to group existing duplicates
  retrospectively).

  ## Examples

      iex> Orchestrator.Photos.normalize_stem("/foo/IMG_001 copy 2.jpg")
      "IMG_001"

      iex> Orchestrator.Photos.normalize_stem("IMG_001 (3).jpg")
      "IMG_001"
  """
  # Trailing-suffix patterns we treat as copy-of-original:
  #   * ` copy`        — macOS Finder
  #   * ` copy 2`      — macOS Finder, numbered
  #   * ` copy_1`      — variant some tools emit
  #   * ` (3)`         — Finder / web-browser
  #   * ` 2`           — macOS Finder bare-number pattern (no "copy" word)
  #   * `_1` … `_99`   — `convert.py`'s `unique_output_path` collision-suffix
  #                      (and Lightroom-style export disambiguators). Capped
  #                      at two digits so camera-numbered files like
  #                      `DSC_1234` (`_1234` = sequence number) don't get
  #                      stripped to `DSC`. CLIP-similarity (0.95) catches
  #                      any remaining false positives.
  #   * `h<6+ hex>`    — short content-hash suffix some older pipeline emitted
  #                      (e.g. `000366490014h645e66.jpg`). Anchored on the `h`
  #                      separator so it can't eat the trailing hex run of a
  #                      bare numeric ID like `000366490014`.
  #
  # The stripper runs recursively (`strip_copy_suffixes/1`) so compound
  # chains like " 2_1" (Finder copy → then auto-renamed again with _N)
  # peel back layer-by-layer to the canonical stem.
  @copy_suffix_re ~r/(?:\s*\(\d+\)|\s+copy(?:[\s_]\d+)?|_\d{1,2}|\s\d{1,2}|h[a-f0-9]{6,})$/i

  def normalize_stem(path) when is_binary(path) do
    path
    |> Path.basename()
    |> Path.rootname()
    |> strip_copy_suffixes()
    |> String.trim()
  end

  # Apply @copy_suffix_re repeatedly so compound chains (e.g. " 2_1": a
  # Finder duplicate that was later auto-renamed with the _N collision
  # suffix) collapse all the way back to the canonical stem.
  defp strip_copy_suffixes(stem) do
    stripped = String.replace(stem, @copy_suffix_re, "")
    if stripped == stem, do: stem, else: strip_copy_suffixes(stripped)
  end

  @doc """
  Scan every usable photo, group by `normalize_stem/1`, **filter each
  group by CLIP cosine similarity to the keeper** (threshold 0.95), and
  assign a shared `dup_group` integer to every group with ≥ 2 surviving
  members. Groups with a single surviving member — or where the keeper
  has no embedding to confirm against — are dropped.

  The CLIP filter exists to kill the false-positive mode where generic
  filenames (`Untitled.jpg`, `Untitled (4).jpg`, …) match by stem but are
  completely different photos. Embeddings are already L2-normalised by
  `/api/v1/embed`, so cosine similarity is just the dot product.

  The "keeper" — the photo a user is most likely to want to KEEP, surfaced
  first in `list_dup_groups/0` — is picked per group by, in order:

    1. Filename **without** a copy/paren suffix (i.e. the original).
    2. Highest `user_rating`.
    3. Most recent `inserted_at`.

  Returns `{n_groups, n_extras}` so the caller can summarise.
  """
  @dup_sim_threshold 0.95
  # Naive epoch used as the tiebreak "earliest possible" timestamp by both
  # sort_candidate_members/1 and sort_dup_members/1. Defined here at the
  # top so both functions capture a non-nil value (module attributes in
  # Elixir capture their current value at function-definition time).
  @epoch ~N[1970-01-01 00:00:00]

  def detect_and_assign_dup_groups do
    photos =
      Repo.all(
        from p in Photo,
          where: p.curation_status in @usable,
          select: {p.id, p.file_path, p.user_rating, p.inserted_at, p.clip_embedding}
      )

    confirmed =
      photos
      |> Enum.group_by(fn {_id, path, _r, _at, _e} -> normalize_stem(path) end)
      |> Enum.filter(fn {_stem, members} -> length(members) > 1 end)
      |> Enum.flat_map(&confirm_with_similarity/1)

    Repo.transaction(fn ->
      from(p in Photo, where: not is_nil(p.dup_group))
      |> Repo.update_all(set: [dup_group: nil])

      confirmed
      |> Enum.with_index(1)
      |> Enum.each(fn {{_stem, members}, group_id} ->
        ids = Enum.map(members, fn {id, _, _, _, _} -> id end)

        from(p in Photo, where: p.id in ^ids)
        |> Repo.update_all(set: [dup_group: group_id])
      end)
    end)

    n_groups = length(confirmed)
    n_extras = confirmed |> Enum.map(fn {_, m} -> length(m) - 1 end) |> Enum.sum()
    {n_groups, n_extras}
  end

  # Within a filename-candidate group, keep only members whose CLIP
  # embedding has cosine_sim >= 0.95 to the keeper's. Drop the group
  # entirely if the keeper lacks an embedding (can't confirm) or if the
  # filter leaves a singleton.
  defp confirm_with_similarity({stem, members}) do
    [keeper | rest] = sort_candidate_members(members)
    {_, _, _, _, keeper_emb} = keeper

    cond do
      is_nil(keeper_emb) ->
        []

      true ->
        confirmed_rest =
          Enum.filter(rest, fn {_id, _path, _r, _at, emb} ->
            emb && cosine_sim(keeper_emb, emb) >= @dup_sim_threshold
          end)

        if confirmed_rest == [], do: [], else: [{stem, [keeper | confirmed_rest]}]
    end
  end

  # Same heuristic as sort_dup_members/1 but operates on the 5-tuple used
  # during detection (id, path, rating, inserted_at, embedding).
  defp sort_candidate_members(members) do
    Enum.sort_by(members, fn {_id, path, rating, inserted_at, _emb} ->
      has_copy = String.match?(Path.rootname(Path.basename(path)), @copy_suffix_re)
      {has_copy, -(rating || 0), -NaiveDateTime.diff(inserted_at || @epoch, @epoch, :second)}
    end)
  end

  # CLIP embeddings come out of /api/v1/embed L2-normalised, so cosine
  # similarity reduces to the dot product.
  defp cosine_sim(a, b) when is_list(a) and is_list(b) do
    a |> Enum.zip(b) |> Enum.reduce(0.0, fn {x, y}, acc -> acc + x * y end)
  end

  @doc """
  Return dup groups for `/duplicates` — each group is a list of photos with
  the "keeper" first, then siblings ordered by (filename has copy suffix,
  rating desc, inserted_at desc).

  The list shape mirrors `list_burst_groups/0` exactly, so the page can treat
  both the same.
  """
  def list_dup_groups do
    photos =
      Repo.all(
        from p in Photo,
          where: not is_nil(p.dup_group) and p.curation_status in @usable,
          select: struct(p, ^@group_fields)
      )

    photos
    |> Enum.group_by(& &1.dup_group)
    # See list_burst_groups/0 — singletons are resolved groups and shouldn't
    # surface in the survey UI.
    |> Enum.filter(fn {_id, members} -> length(members) > 1 end)
    |> Enum.map(fn {gid, members} -> {gid, sort_dup_members(members)} end)
    |> Enum.sort_by(fn {group_id, _} -> group_id end)
  end

  # Keeper-first ordering. Same heuristic as detect_and_assign_dup_groups/0:
  # original (no copy suffix) > highest rating > most recent. All three
  # criteria are negated (or use a "false sorts first" boolean) so the
  # plain ascending Enum.sort_by puts the keeper first.
  defp sort_dup_members(members) do
    Enum.sort_by(members, fn p ->
      has_copy = String.match?(Path.rootname(Path.basename(p.file_path)), @copy_suffix_re)
      rating = -(p.user_rating || 0)
      neg_age = -NaiveDateTime.diff(p.inserted_at || @epoch, @epoch, :second)
      {has_copy, rating, neg_age}
    end)
  end

  @doc """
  Remove a tag (case-insensitive) from a photo's `suggested_tags` list.

  No-op if the tag is not present.

  ## Parameters

    * `id` — photo primary key.
    * `tag` — tag string to remove.

  ## Returns

    * `{:ok, %Photo{}}` | `{:error, %Ecto.Changeset{}}`
  """
  def delete_tag(id, tag) do
    photo = get_photo!(id)

    new_tags =
      Enum.reject(photo.suggested_tags || [], &(String.downcase(&1) == String.downcase(tag)))

    photo |> Photo.changeset(%{suggested_tags: new_tags}) |> Repo.update()
  end

  @doc """
  Hard-delete a photo: remove the file from disk and tombstone the row to
  `"rejected"` with `url: nil`.

  Used by the gallery's explicit delete button (and recursively by
  `empty_trash/0`). Irreversible — there is no undo. For a reversible
  decision use `reject_photo/1` instead.

  ## Parameters

    * `id` — photo primary key.

  ## Returns

    * `{:ok, %Photo{}}` after the row is updated. The on-disk file is best-effort
      removed (missing file is ignored).
    * `{:error, %Ecto.Changeset{}}` if the update fails.

  ## Examples

      Orchestrator.Photos.delete_photo(42)
  """
  def delete_photo(id) do
    photo = get_photo!(id)

    if photo.file_path && File.exists?(photo.file_path) do
      File.rm(photo.file_path)
    end

    photo
    |> Photo.changeset(%{curation_status: "rejected", url: nil})
    |> Repo.update()
  end

  @doc """
  Soft-reject a photo: mark the row `"rejected"` but leave the file on disk
  so the decision can be reversed via `restore_photo/1`.

  Used by the loupe view's `x` key during culling and by the gallery's
  multi-select "Reject" button.

  ## Parameters

    * `id` — photo primary key.

  ## Returns

    * `{:ok, %Photo{}}` | `{:error, %Ecto.Changeset{}}`

  ## Examples

      Orchestrator.Photos.reject_photo(42)
  """
  def reject_photo(id) do
    photo = get_photo!(id)

    photo
    |> Photo.changeset(%{
      curation_status: "rejected",
      failure_reason: rejected_reason(photo)
    })
    |> Repo.update()
  end

  # A rejected photo keeps a reason only if it was never described, which is
  # how `restore_photo/1` knows to offer a retry instead of calling it done.
  defp rejected_reason(%Photo{curation_status: "pending"}), do: @not_described
  defp rejected_reason(%Photo{failure_reason: reason}), do: reason

  @doc """
  Restore a soft-rejected photo: `"complete"`, or `"failed"` (retryable) if it
  was rejected before it got a description.

  Only works when the file is still on disk — i.e. the photo was rejected
  via `reject_photo/1`, not via `delete_photo/1` or `empty_trash/0`.

  ## Parameters

    * `id` — photo primary key.

  ## Returns

    * `{:ok, %Photo{}}` on success.
    * `{:error, :not_rejected}` if the photo is not currently rejected.
    * `{:error, :file_missing}` if the underlying file no longer exists.
    * `{:error, %Ecto.Changeset{}}` on update failure.

  ## Examples

      Orchestrator.Photos.restore_photo(42)
  """
  def restore_photo(id) do
    photo = get_photo!(id)

    cond do
      photo.curation_status != "rejected" ->
        {:error, :not_rejected}

      is_nil(photo.file_path) or not File.exists?(photo.file_path) ->
        {:error, :file_missing}

      true ->
        photo
        |> Photo.changeset(%{
          curation_status: if(photo.failure_reason, do: "failed", else: "complete")
        })
        |> Repo.update()
    end
  end

  @doc """
  Empty the trash: hard-delete every soft-rejected photo (both file and row).

  Walks every `"rejected"` row, removes the file when present, and deletes
  the DB row regardless. Counts how many had a missing file so the UI can
  surface drift.

  ## Returns

    * `{deleted, missing}` — both `non_neg_integer()`. `deleted` is the
      total number of rows removed; `missing` is the subset whose file was
      already absent on disk.

  ## Examples

      Orchestrator.Photos.empty_trash()
      # => {12, 0}
  """
  def empty_trash do
    rejected =
      Repo.all(from p in Photo, where: p.curation_status == "rejected")

    {deleted, missing} =
      Enum.reduce(rejected, {0, 0}, fn photo, {d, m} ->
        cond do
          is_nil(photo.file_path) ->
            Repo.delete(photo)
            {d + 1, m + 1}

          File.exists?(photo.file_path) ->
            File.rm(photo.file_path)
            Repo.delete(photo)
            {d + 1, m}

          true ->
            Repo.delete(photo)
            {d + 1, m + 1}
        end
      end)

    {deleted, missing}
  end

  @doc """
  Bulk-set the project name on a list of photos in a single update.

  Empty string (or all-whitespace) clears the project field. Bypasses the
  changeset for speed — there is no per-row validation here.

  ## Parameters

    * `ids` — list of photo primary keys.
    * `project` — project name string, or `""` to clear.

  ## Returns

    * `{:ok, n_updated}` where `n_updated :: non_neg_integer()`.

  ## Examples

      Orchestrator.Photos.bulk_set_project([1, 2, 3], "wabi-sabi")
      # => {:ok, 3}
  """
  def bulk_set_project(ids, project) when is_list(ids) do
    project = if is_binary(project), do: String.trim(project), else: ""
    project = if project == "", do: nil, else: project

    {n, _} =
      Repo.update_all(
        from(p in Photo, where: p.id in ^ids),
        set: [
          project: project,
          updated_at: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
        ]
      )

    {:ok, n}
  end

  @doc """
  Bulk soft-reject a list of photos in a single update.

  Equivalent to calling `reject_photo/1` on each id, but in one query and
  bypassing the changeset for speed. Files stay on disk; restore via
  `restore_photo/1`.

  ## Parameters

    * `ids` — list of photo primary keys.

  ## Returns

    * `{:ok, n_updated}` where `n_updated :: non_neg_integer()`.

  ## Examples

      Orchestrator.Photos.bulk_reject([4, 5, 6])
      # => {:ok, 3}
  """
  def bulk_reject(ids) when is_list(ids) do
    # See rejected_reason/1.
    Repo.update_all(
      from(p in Photo, where: p.id in ^ids and p.curation_status == "pending"),
      set: [failure_reason: @not_described]
    )

    {n, _} =
      Repo.update_all(
        from(p in Photo, where: p.id in ^ids),
        set: [
          curation_status: "rejected",
          updated_at: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
        ]
      )

    {:ok, n}
  end

  @doc """
  Ids of the photos still to be rated or rejected, the likeliest favourites
  first. Just ids, because the queue can hold the whole library.
  """
  def cull_queue_ids do
    Repo.all(
      from p in Photo,
        where: p.curation_status in @usable and is_nil(p.user_rating),
        order_by: [desc_nulls_last: p.preference_score, desc: p.inserted_at],
        select: p.id
    )
  end

  @doc "Ids of the rated photos, lowest rating first."
  def rate_queue_ids do
    Repo.all(
      from p in Photo,
        where: p.curation_status in @usable and not is_nil(p.user_rating),
        order_by: [asc: p.user_rating, desc: p.inserted_at],
        select: p.id
    )
  end

  @doc """
  Count photos awaiting cull (usable and unrated).

  Cheap aggregate used by UI badges in the navigation header and the
  loupe view's mode tabs.

  ## Returns

    * `non_neg_integer()`

  ## Examples

      iex> Orchestrator.Photos.count_pending_cull()
      0
  """
  def count_pending_cull do
    Repo.aggregate(
      from(p in Photo, where: p.curation_status in @usable and is_nil(p.user_rating)),
      :count
    )
  end

  @doc """
  Count rated photos that aren't rejected.

  Used by the loupe view's "Rate" tab badge.

  ## Returns

    * `non_neg_integer()`
  """
  def count_rated do
    Repo.aggregate(
      from(p in Photo, where: p.curation_status in @usable and not is_nil(p.user_rating)),
      :count
    )
  end

  @doc """
  Count soft-rejected (trash) photos.

  Used by the gallery's "Rejected" filter tab to show how many entries the
  Empty Trash button would clear.

  ## Returns

    * `non_neg_integer()`
  """
  def count_rejected do
    Repo.aggregate(from(p in Photo, where: p.curation_status == "rejected"), :count)
  end

  @doc "Tell every open page about a change to the library."
  def broadcast(message),
    do: Phoenix.PubSub.broadcast(Orchestrator.PubSub, "photo_updates", message)

  @doc "The photo stored at `file_path`, or `nil`."
  def get_by_file_path(file_path), do: Repo.get_by(Photo, file_path: file_path)

  @doc "Whether this original has been imported, so a rerun doesn't repeat it."
  def imported_from?(source_path),
    do: Repo.exists?(from p in Photo, where: p.source_path == ^source_path)

  @doc """
  Store the AI worker's description of a photo.

  Rereads the row first: describing takes long enough that the user may have
  rated, tagged or rejected the photo meanwhile. Their tags are kept, and a
  rejected photo stays rejected.
  """
  def describe_photo(id, metadata) do
    photo = get_photo!(id)

    attrs = %{
      subject: metadata["subject"],
      artistic_mood: metadata["artistic_mood"],
      lighting_critique: metadata["lighting_critique"],
      content_type: metadata["content_type"],
      suggested_tags: Enum.uniq((metadata["suggested_tags"] || []) ++ photo.suggested_tags),
      failure_reason: nil
    }

    attrs =
      if photo.curation_status == "rejected",
        do: attrs,
        else: Map.put(attrs, :curation_status, "complete")

    photo |> Photo.changeset(attrs) |> Repo.update()
  end

  @doc "Record that describing a photo failed for good. The photo stays usable."
  def mark_undescribed(id, reason) do
    from(p in Photo, where: p.id == ^id and p.curation_status == "pending")
    |> set_failed(reason)
  end

  @doc "Mark every photo still waiting for a description as failed, e.g. on Stop."
  def fail_pending(reason) do
    from(p in Photo, where: p.curation_status == "pending") |> set_failed(reason)
  end

  defp set_failed(query, reason) do
    {count, _} =
      Repo.update_all(query,
        set: [
          curation_status: "failed",
          failure_reason: reason,
          updated_at: NaiveDateTime.utc_now(:second)
        ]
      )

    count
  end

  @doc """
  Put a photo whose description failed back in the waiting state, in place, so
  its rating, tags and project survive. Use `Orchestrator.Ingest.retry/1` to
  also queue the work.
  """
  def retry_failed(id) do
    case Repo.get(Photo, id) do
      %Photo{curation_status: "failed"} = photo ->
        photo
        |> Photo.changeset(%{curation_status: "pending", failure_reason: nil})
        |> Repo.update()

      _ ->
        {:error, :not_found}
    end
  end

  @doc """
  Return every named project with its photo count and a cover image URL.

  Used by the projects landing page to render the project grid. The cover
  is the highest-`preference_score` photo in that project (newest as tie-break).

  ## Returns

    * `[%{name: String.t(), count: non_neg_integer(), cover_url: String.t() | nil}]`

  ## Examples

      Orchestrator.Photos.list_projects_with_covers()
      # => [%{name: "wabi-sabi", count: 14, cover_url: "/uploads/x.jpg"}, ...]
  """
  def list_projects_with_covers do
    counts =
      Repo.all(
        from p in Photo,
          where:
            not is_nil(p.project) and p.project != "" and
              p.curation_status in @usable,
          group_by: p.project,
          select: {p.project, count(p.id)},
          order_by: p.project
      )

    Enum.map(counts, fn {name, count} ->
      cover =
        Repo.one(
          from p in Photo,
            where: p.project == ^name and not is_nil(p.url) and p.curation_status in @usable,
            order_by: [desc_nulls_last: p.preference_score, desc: p.inserted_at],
            limit: 1,
            select: p.url
        )

      %{name: name, count: count, cover_url: cover}
    end)
  end

  @doc """
  Append a tag to a photo's `suggested_tags`.

  Trims whitespace and dedupes case-insensitively. Empty strings are
  ignored. Duplicates are silently dropped — the call still succeeds and
  returns the unchanged photo.

  ## Parameters

    * `id` — photo primary key.
    * `tag` — tag string to append.

  ## Returns

    * `{:ok, %Photo{}}` | `{:error, %Ecto.Changeset{}}`
  """
  def add_tag(id, tag) do
    tag = String.trim(tag)
    photo = get_photo!(id)
    existing = Enum.map(photo.suggested_tags || [], &String.downcase/1)

    if tag != "" and String.downcase(tag) not in existing do
      new_tags = (photo.suggested_tags || []) ++ [tag]
      photo |> Photo.changeset(%{suggested_tags: new_tags}) |> Repo.update()
    else
      {:ok, photo}
    end
  end

  @doc """
  Fetch every photo approved for blog export.

  "Approved" means: a user rating exists *and* either the rating is ≥4,
  `manual_match` is true, or `preference_score` meets `match_threshold/0`.
  Unrated photos are never included so the user's deliberate judgment is
  always part of the cut.

  ## Returns

    * `[%Photo{}]` — newest first.
  """
  def list_approved do
    threshold = @match_threshold

    Repo.all(
      from p in Photo,
        where:
          not is_nil(p.user_rating) and
            (p.user_rating >= 4 or p.manual_match == true or p.preference_score >= ^threshold),
        order_by: [desc: p.inserted_at]
    )
  end

  @doc """
  Compute the user's learned tag preference profile from rating history.

  Walks every rated photo, lowercases each suggested tag, and computes the
  mean rating across all photos that carry that tag. The result is the
  user's implicit "what I like" signal — fed into `vibe_score/2`.

  ## Returns

    * `%{String.t() => float()}` — `%{tag => mean_rating}`. Empty when
      there are no rated photos yet.

  ## Examples

      Orchestrator.Photos.tag_affinity_profile()
      # => %{"street" => 4.2, "macro" => 2.1, ...}
  """
  def tag_affinity_profile do
    rated =
      Repo.all(
        from p in Photo,
          where: not is_nil(p.user_rating),
          select: {p.suggested_tags, p.user_rating}
      )

    rated
    |> Enum.flat_map(fn {tags, rating} -> Enum.map(tags, &{String.downcase(&1), rating}) end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {tag, ratings} -> {tag, Enum.sum(ratings) / length(ratings)} end)
  end

  @doc """
  Compute a 0–100 "vibe score" for a photo against the user's affinity
  profile.

  Looks up each tag in the profile, drops misses, and averages the surviving
  ratings on the 1..5 scale before normalizing to 0..100. Returns `nil` when
  there is no signal — either an empty profile or a photo whose tags
  produced no matches — so the UI can fall back to `preference_score`.

  ## Parameters

    * `photo` — `%Photo{}` whose `suggested_tags` are scored.
    * `profile` — affinity profile from `tag_affinity_profile/0`.

  ## Returns

    * `0..100` integer on success.
    * `nil` when there is no signal.

  ## Examples

      profile = Orchestrator.Photos.tag_affinity_profile()
      Orchestrator.Photos.vibe_score(photo, profile)
      # => 78
  """
  def vibe_score(%Photo{suggested_tags: tags}, profile), do: vibe_score_for_tags(tags, profile)

  @doc """
  Like `vibe_score/2` but takes a raw `suggested_tags` list instead of a full
  `%Photo{}`. Lets the gallery rank the whole library from a lightweight
  `{id, tags, preference_score}` projection without loading full photo structs
  (and decoding every clip_embedding blob) just to sort.
  """
  def vibe_score_for_tags(_tags, profile) when map_size(profile) == 0, do: nil
  def vibe_score_for_tags(nil, _profile), do: nil
  def vibe_score_for_tags([], _profile), do: nil

  def vibe_score_for_tags(tags, profile) do
    scores =
      tags
      |> Enum.map(&Map.get(profile, String.downcase(&1)))
      |> Enum.reject(&is_nil/1)

    if scores == [] do
      nil
    else
      mean = Enum.sum(scores) / length(scores)
      # normalize 1-5 → 0-100
      round((mean - 1) / 4 * 100)
    end
  end
end
