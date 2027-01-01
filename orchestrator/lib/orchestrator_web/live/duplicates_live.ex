defmodule OrchestratorWeb.DuplicatesLive do
  @moduledoc """
  Choosing between photos that are nearly the same, at `/duplicates`.

  `?show=bursts` has photos taken moments apart, `?show=copies` files with names
  like "X copy.jpg". Both come as groups with the suggested keeper first. Kept
  photos leave their group, the rest are rejected, and the last decision can be
  undone until the next search for groups, which numbers them afresh.
  """

  use OrchestratorWeb, :live_view

  import Ecto.Query, only: [from: 2]

  alias Orchestrator.{Photos, Repo}
  alias Orchestrator.Workers.{BurstDetectionWorker, DupDetectionWorker}

  @per_page 10
  # Photos shown in a group before "Show more".
  @shown 6
  @unfinished ~w(available scheduled executing retryable)

  @scores [
    {:sharpness_score, "Sharpness", "Sharpest"},
    {:exposure_score, "Exposure", "Best exposed"},
    {:technical_score, "Quality", nil},
    {:preference_score, "Your taste", "Closest to your taste"}
  ]

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Orchestrator.PubSub, "photo_updates")

    {:ok,
     assign(socket,
       show: nil,
       # photo id => keep it?, where the user has clicked. Others get the suggestion.
       choices: %{},
       expanded: MapSet.new(),
       last: nil,
       compare: nil,
       timer: nil
     )}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    show = if params["show"] == "copies", do: :copies, else: :bursts

    page =
      case Integer.parse(params["page"] || "") do
        {page, ""} -> page
        _ -> 1
      end

    socket =
      if show == socket.assigns.show,
        do: socket,
        else: assign(socket, show: show, compare: nil, expanded: MapSet.new())

    {:noreply,
     socket
     |> assign(page_title: title(show), page: page)
     |> load()
     |> check_search()}
  end

  # ── choosing ─────────────────────────────────────────────────────────────

  @impl Phoenix.LiveView
  def handle_event("search", _params, socket) do
    if socket.assigns.search != :running, do: Oban.insert(worker(socket.assigns.show).new(%{}))
    {:noreply, check_search(socket)}
  end

  def handle_event("toggle", %{"id" => id}, socket),
    do: {:noreply, toggle(socket, String.to_integer(id))}

  def handle_event("expand", %{"group" => id}, socket),
    do: {:noreply, update(socket, :expanded, &MapSet.put(&1, String.to_integer(id)))}

  def handle_event("decide", %{"group" => id}, socket) do
    case find_group(socket.assigns, id) do
      nil -> {:noreply, socket}
      group -> {:noreply, decide(socket, [group])}
    end
  end

  def handle_event("decide_all", _params, socket),
    do: {:noreply, decide(socket, socket.assigns.groups)}

  def handle_event("dismiss", %{"group" => id}, socket) do
    case find_group(socket.assigns, id) do
      nil ->
        {:noreply, socket}

      {_, photos} = group ->
        text = "Ungrouped #{count(photos)}. None were rejected."
        {:noreply, finish(socket, [group], ids(photos), [], text)}
    end
  end

  def handle_event("undo", _params, %{assigns: %{last: %{} = last}} = socket) do
    missing = Photos.undo_groups(field(last.show), last.groups, last.rejected)

    socket =
      if missing > 0,
        do: put_flash(socket, :error, "#{count(missing)} couldn't be put back: already deleted."),
        else: put_flash(socket, :info, "Undone.")

    first = last.groups |> Map.keys() |> Enum.min()
    index = Enum.find_index(list_groups(last.show), fn {id, _} -> id == first end) || 0

    {:noreply,
     socket
     |> assign(:last, nil)
     |> push_patch(to: page_path(last.show, div(index, @per_page) + 1))}
  end

  def handle_event("undo", _params, socket), do: {:noreply, socket}

  # ── comparing ────────────────────────────────────────────────────────────

  def handle_event("compare", %{"group" => group_id, "id" => id}, socket) do
    with {group_id, photos} <- find_group(socket.assigns, group_id),
         %{id: id} = photo <- Enum.find(photos, &("#{&1.id}" == id)) do
      other = Enum.find(photos, &(&1.id != photo.id)).id
      compare = %{group: group_id, active: id, other: other, side: false, zoom: 2}
      {:noreply, assign(socket, :compare, compare)}
    else
      _ -> {:noreply, socket}
    end
  end

  # The window may have closed between a key press and its arrival.
  def handle_event(event, _params, %{assigns: %{compare: nil}} = socket)
      when event in ~w(compare_key look_at compare_with zoom),
      do: {:noreply, socket}

  def handle_event("compare_key", %{"key" => key}, socket) do
    %{compare: compare} = socket.assigns
    {_, photos} = group = find_group(socket.assigns, compare.group)
    index = Enum.find_index(photos, &(&1.id == compare.active))

    socket =
      case String.downcase(key) do
        "escape" -> assign(socket, :compare, nil)
        "arrowright" -> look_at(socket, next(photos, index + 1))
        "arrowleft" -> look_at(socket, next(photos, index - 1))
        flip when flip in [" ", "f"] -> look_at(socket, compare.other)
        "s" -> assign(socket, :compare, %{compare | side: !compare.side})
        "k" -> toggle(socket, compare.active)
        "x" -> reject_now(socket, group, index)
        _ -> socket
      end

    {:noreply, socket}
  end

  def handle_event("look_at", %{"id" => id}, socket),
    do: {:noreply, look_at(socket, String.to_integer(id))}

  def handle_event("compare_with", %{"id" => id}, socket) do
    compare = socket.assigns.compare
    id = String.to_integer(id)
    other = if id == compare.active, do: compare.other, else: id
    {:noreply, assign(socket, :compare, %{compare | other: other})}
  end

  def handle_event("zoom", %{"zoom" => zoom}, socket),
    do: {:noreply, update(socket, :compare, &%{&1 | zoom: String.to_integer(zoom)})}

  # ── searches finishing ───────────────────────────────────────────────────

  @impl Phoenix.LiveView
  def handle_info({:burst_detection_complete, n}, socket),
    do: {:noreply, searched(socket, :bursts, n)}

  def handle_info({:dup_detection_complete, n}, socket),
    do: {:noreply, searched(socket, :copies, n)}

  # A search that fails, or has too few photos to look at, doesn't announce it.
  def handle_info(:check_search, socket) do
    socket = check_search(socket)
    {:noreply, if(socket.assigns.search == :running, do: socket, else: load(socket))}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # Groups have new numbers now, so an older decision can't be put back.
  defp searched(socket, show, n) do
    last = socket.assigns.last
    socket = if last && last.show == show, do: assign(socket, :last, nil), else: socket

    if show == socket.assigns.show do
      socket
      |> assign(compare: nil, search: :done, expanded: MapSet.new())
      |> put_flash(:info, if(n > 0, do: "Found #{groups(n)}.", else: "Nothing found."))
      |> load()
    else
      socket
    end
  end

  # The jobs are kept, so they also say whether anyone ever searched.
  defp check_search(socket) do
    worker = inspect(worker(socket.assigns.show))

    state =
      Repo.one(
        from j in Oban.Job,
          where: j.worker == ^worker,
          order_by: [desc: j.id],
          limit: 1,
          select: j.state
      )

    search =
      case state do
        nil -> :never
        "completed" -> :done
        state when state in @unfinished -> :running
        _ -> :failed
      end

    if timer = socket.assigns.timer, do: Process.cancel_timer(timer)

    timer =
      if search == :running and connected?(socket),
        do: Process.send_after(self(), :check_search, 1500)

    assign(socket, search: search, timer: timer)
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp load(socket) do
    groups = list_groups(socket.assigns.show)
    pages = max(1, ceil(length(groups) / @per_page))
    socket = assign(socket, groups: groups, pages: pages)
    page = socket.assigns.page |> min(pages) |> max(1)
    assign(socket, page: page, compare: still_there(socket.assigns))
  end

  defp still_there(%{compare: nil}), do: nil

  defp still_there(%{compare: compare} = assigns) do
    with {_, photos} <- find_group(assigns, compare.group),
         [] <- [compare.active, compare.other] -- ids(photos) do
      compare
    else
      _ -> nil
    end
  end

  defp list_groups(:bursts), do: Photos.list_burst_groups()
  defp list_groups(:copies), do: Photos.list_dup_groups()

  defp field(:bursts), do: :burst_group
  defp field(:copies), do: :dup_group

  defp worker(:bursts), do: BurstDetectionWorker
  defp worker(:copies), do: DupDetectionWorker

  defp page_path(show, page \\ 1)
  defp page_path(show, 1), do: ~p"/duplicates?show=#{show}"
  defp page_path(show, page), do: ~p"/duplicates?show=#{show}&page=#{page}"

  defp find_group(assigns, id), do: Enum.find(assigns.groups, fn {g, _} -> "#{g}" == "#{id}" end)
  defp ids(photos), do: Enum.map(photos, & &1.id)

  defp kept(choices, [suggested | _] = photos),
    do: Enum.filter(photos, &Map.get(choices, &1.id, &1.id == suggested.id))

  defp toggle(socket, id) do
    photos =
      Enum.find_value(socket.assigns.groups, [], fn {_, photos} ->
        if id in ids(photos), do: photos
      end)

    if photos == [] do
      socket
    else
      keep? = id not in ids(kept(socket.assigns.choices, photos))
      update(socket, :choices, &Map.put(&1, id, keep?))
    end
  end

  defp decide(socket, groups) do
    {keep, reject} = tally(socket.assigns.choices, groups)
    finish(socket, groups, keep, reject, "Kept #{length(keep)}, rejected #{length(reject)}.")
  end

  defp tally(choices, groups) do
    all = Enum.flat_map(groups, fn {_, photos} -> ids(photos) end)
    keep = Enum.flat_map(groups, fn {_, photos} -> ids(kept(choices, photos)) end)
    {keep, all -- keep}
  end

  defp finish(socket, [], _keep, _reject, _text), do: socket

  defp finish(%{assigns: %{show: show}} = socket, groups, keep, reject, text) do
    if reject != [], do: Photos.bulk_reject(reject)
    Photos.ungroup(field(show), keep)
    groups = Map.new(groups, fn {id, photos} -> {id, ids(photos)} end)

    socket
    |> clear_flash()
    |> assign(:last, %{show: show, text: text, groups: groups, rejected: reject})
    |> load()
  end

  defp next(photos, index), do: Enum.at(photos, rem(index, length(photos))).id

  # Looking at the photo it's compared with swaps the two.
  defp look_at(%{assigns: %{compare: compare}} = socket, id) do
    other = if id == compare.other, do: compare.active, else: compare.other
    assign(socket, :compare, %{compare | active: id, other: other})
  end

  defp reject_now(%{assigns: %{compare: compare}} = socket, {group_id, photos} = group, index) do
    socket = finish(socket, [group], [], [compare.active], "Rejected 1 photo.")

    case find_group(socket.assigns, group_id) do
      nil ->
        socket

      {_, left} ->
        # The one photo chosen may be the one that went. Suggest again, rather
        # than offer to reject the rest.
        socket =
          if kept(socket.assigns.choices, left) == [],
            do: update(socket, :choices, &Map.drop(&1, ids(photos))),
            else: socket

        active = Enum.at(left, min(index, length(left) - 1)).id

        other =
          if compare.other == active,
            do: Enum.find(left, &(&1.id != active)).id,
            else: compare.other

        assign(socket, :compare, %{compare | active: active, other: other})
    end
  end

  @doc false
  def reason(:copies, [suggested, next | _]) do
    cond do
      !copy_name?(suggested) and copy_name?(next) ->
        "Its name has no “copy” or number added, so it's most likely the original."

      (suggested.user_rating || 0) > (next.user_rating || 0) ->
        "You gave it the most stars."

      true ->
        "It was added last."
    end
  end

  def reason(:bursts, [suggested, next | _] = photos) do
    lead = lead(suggested.sharpness_score, next.sharpness_score)
    exposure_lead = lead(suggested.exposure_score, next.exposure_score)
    taste_lead = lead(suggested.preference_score, next.preference_score)

    cond do
      lead == nil -> "Not every photo has been measured yet, so have a look yourself."
      lead >= 30 -> "Clearly #{sharpest_of(length(photos))}."
      lead > 6 -> "It's #{sharpest_of(length(photos))}."
      lead > 0 -> "Only a little sharper than the next one, so have a look yourself."
      (exposure_lead || 0) > 0 -> "As sharp as the next one, and better exposed."
      (taste_lead || 0) > 0 -> "As sharp as the next one, and closer to your taste."
      true -> "It's a tie, so pick the one you like best."
    end
  end

  defp sharpest_of(2), do: "the sharper of the two"
  defp sharpest_of(n), do: "the sharpest of the #{n}"

  defp lead(a, b), do: if(a && b, do: a - b)

  @doc "What each photo is best at in its group, as `%{photo_id => [label]}`. Ties have no best."
  def strengths(photos) do
    for {key, _, label} <- @scores,
        label,
        [{best, photo}, {next, _} | _] <-
          [photos |> Enum.map(&{Map.get(&1, key) || -1, &1}) |> Enum.sort_by(&elem(&1, 0), :desc)],
        best > next,
        reduce: %{} do
      found -> Map.update(found, photo.id, [label], &(&1 ++ [label]))
    end
  end

  @doc "Whether the file is named like a copy of another."
  def copy_name?(%{file_path: path}),
    do: Photos.normalize_stem(path) != path |> Path.basename() |> Path.rootname()

  # ── words ────────────────────────────────────────────────────────────────

  defp title(:bursts), do: "Bursts"
  defp title(:copies), do: "Copies"

  defp count(photos) when is_list(photos), do: count(length(photos))
  defp count(1), do: "1 photo"
  defp count(n), do: "#{n} photos"

  defp groups(1), do: "1 group"
  defp groups(n), do: "#{n} groups"

  defp decide_label(0, rejected), do: "Reject all #{rejected}"
  defp decide_label(kept, 0), do: "Keep all #{kept}"
  defp decide_label(kept, rejected), do: "Keep #{kept}, reject #{rejected}"

  defp fate(_kept, 0), do: "Nothing gets rejected."
  defp fate(0, n), do: "All #{n} go to Rejected, where you can restore them."
  defp fate(_kept, 1), do: "The other one goes to Rejected, where you can restore it."
  defp fate(_kept, n), do: "The other #{n} go to Rejected, where you can restore them."

  defp when_taken(nil), do: nil
  defp when_taken(at), do: Calendar.strftime(at, "%-d %B %Y, %H:%M")

  defp time(nil), do: nil
  defp time(at), do: Calendar.strftime(at, "%H:%M:%S")

  defp name(photo), do: Path.basename(photo.file_path)

  # ── page ─────────────────────────────────────────────────────────────────

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <div class="min-h-screen bg-paper font-serif text-ink">
      <Layouts.site_header active={:gallery} flash={@flash} />
      <div id="duplicates" phx-hook=".ToTop" data-page={@page} class="px-6 py-8 pb-28 md:px-10">
        <.link navigate={~p"/gallery"} class="font-sans text-sm text-ink-soft hover:text-ink">
          ← Gallery
        </.link>
        <nav class="mt-3 mb-6 flex gap-1.5 font-sans text-sm">
          <.link
            :for={show <- [:bursts, :copies]}
            patch={page_path(show)}
            aria-current={@show == show && "page"}
            class={[
              "rounded-full px-4 py-2 transition-colors",
              if(@show == show,
                do: "bg-kitty font-semibold",
                else: "text-ink-soft hover:bg-kitty-soft hover:text-ink"
              )
            ]}
          >
            {title(show)}
          </.link>
        </nav>

        <div class="mb-8 flex max-w-7xl flex-wrap items-end justify-between gap-6">
          <div class="max-w-xl">
            <h1 class="text-4xl font-black tracking-tight">{title(@show)}</h1>
            <p :if={@groups != []} class="mt-2 font-sans text-sm text-ink-soft">
              {if @show == :bursts,
                do: "You took several nearly the same. Keep the best.",
                else: "You have the same photo more than once. Keep the original."} Click a photo to keep it or not.
              <span class="whitespace-nowrap">{groups(length(@groups))} to go.</span>
            </p>
          </div>
          <div :if={@groups != []} class="flex flex-wrap gap-3 font-sans text-sm">
            <button
              type="button"
              phx-click="search"
              disabled={@search == :running}
              class="rounded-full border border-line bg-white px-6 py-3 transition-colors hover:bg-kitty-soft disabled:hover:bg-white"
            >
              {if @search == :running, do: "Looking…", else: "Look again"}
            </button>
            <.decide_all :if={length(@groups) > 1} groups={@groups} choices={@choices} />
          </div>
        </div>

        <p
          :if={@search == :failed and @groups != []}
          role="alert"
          class="mb-6 font-sans text-sm text-[#a3324f]"
        >
          Looking for more didn't work. Try again in a minute.
        </p>

        <.nothing :if={@groups == []} show={@show} search={@search} />

        <div class="max-w-7xl space-y-8">
          <.group
            :for={{id, photos} <- Enum.slice(@groups, (@page - 1) * per_page(), per_page())}
            id={id}
            photos={photos}
            show={@show}
            choices={@choices}
            expanded={id in @expanded}
          />
        </div>

        <nav
          :if={@pages > 1}
          aria-label="Pages"
          class="mt-10 flex max-w-7xl items-center justify-center gap-2 font-sans text-sm"
        >
          <.link :if={@page > 1} patch={page_path(@show, @page - 1)} class={pill()}>← Previous</.link>
          <span class="px-3 tabular-nums text-ink-soft">Page {@page} of {@pages}</span>
          <.link :if={@page < @pages} patch={page_path(@show, @page + 1)} class={pill()}>
            Next →
          </.link>
        </nav>
      </div>

      <div
        :if={@last && !@compare}
        id="undo"
        role="status"
        class="fixed bottom-6 left-1/2 z-30 flex w-max max-w-[calc(100vw-2rem)] -translate-x-1/2 items-center gap-4 rounded-full bg-ink py-2 pr-2 pl-6 font-sans text-sm text-white shadow-lg shadow-ink/20"
      >
        {@last.text}
        <button
          type="button"
          phx-click="undo"
          class="rounded-full bg-kitty px-5 py-2 font-semibold text-ink transition hover:brightness-95"
        >
          Undo
        </button>
      </div>

      <.compare
        :if={@compare}
        {@compare}
        show={@show}
        photos={@groups |> List.keyfind(@compare.group, 0) |> elem(1)}
        choices={@choices}
        last={@last}
      />

      <script :type={Phoenix.LiveView.ColocatedHook} name=".ToTop">
        export default {
          mounted() { this.page = this.el.dataset.page },
          updated() {
            if (this.page !== this.el.dataset.page) window.scrollTo(0, 0)
            this.page = this.el.dataset.page
          }
        }
      </script>
    </div>
    """
  end

  defp per_page, do: @per_page

  defp pill,
    do:
      "rounded-full border border-line bg-white px-5 py-2.5 transition-colors hover:bg-kitty-soft"

  defp decide_all(assigns) do
    {keep, reject} = tally(assigns.choices, assigns.groups)
    assigns = assign(assigns, keep: length(keep), reject: length(reject))

    ~H"""
    <button
      type="button"
      phx-click="decide_all"
      data-confirm={"Decide all #{length(@groups)} groups at once?\n\nThis keeps #{count(@keep)} and rejects #{@reject}: your choices where you've made them, and the suggested photo everywhere else.\n\nRejected photos can be restored, and you can undo this right after."}
      class="rounded-full border border-line bg-white px-6 py-3 font-semibold transition-colors hover:bg-kitty-soft"
    >
      Keep the best of all {length(@groups)} groups
    </button>
    """
  end

  defp nothing(assigns) do
    ~H"""
    <div id="nothing" role="status" class="py-20 text-center font-sans text-sm text-ink-soft">
      <div class={@search == :running && "motion-safe:animate-bounce"}>
        <Layouts.bow class="mx-auto mb-5 h-10 w-16" />
      </div>
      <p class="font-serif text-xl italic">
        {case {@search, @show} do
          {:running, :bursts} -> "Looking for bursts…"
          {:running, :copies} -> "Looking for copies…"
          {:failed, _} -> "That didn't work."
          {:done, _} -> "Nothing to choose between."
          {:never, :bursts} -> "Not looked for bursts yet."
          {:never, :copies} -> "Not looked for copies yet."
        end}
      </p>
      <p class="mx-auto mt-3 max-w-md">
        {case {@search, @show} do
          {:running, _} ->
            "This can take a minute. You can leave this page, and it carries on."

          {:failed, _} ->
            "Part of Fineshyt may still be starting. Try again in a minute."

          {:done, _} ->
            "Look again after you import more photos."

          {:never, :bursts} ->
            "Fineshyt can find photos you took moments apart that look nearly the same, and suggest the best of each. Nothing is rejected until you say so."

          {:never, :copies} ->
            "Fineshyt can find the same photo saved more than once, with names like “Beach copy” or “Beach (2)”. Nothing is rejected until you say so."
        end}
      </p>
      <button
        :if={@search != :running}
        type="button"
        phx-click="search"
        class="mt-6 rounded-full bg-kitty px-8 py-4 text-base font-bold text-ink transition hover:brightness-95"
      >
        {case {@search, @show} do
          {:failed, _} -> "Try again"
          {:done, _} -> "Look again"
          {_, :bursts} -> "Find bursts"
          {_, :copies} -> "Find copies"
        end}
      </button>
    </div>
    """
  end

  defp group(%{photos: photos} = assigns) do
    kept = ids(kept(assigns.choices, photos))

    assigns =
      assign(assigns,
        n: length(photos),
        kept: kept,
        rejected: length(photos) - length(kept),
        visible: if(assigns.expanded, do: photos, else: Enum.take(photos, @shown)),
        strengths: if(assigns.show == :bursts, do: strengths(photos), else: %{})
      )

    ~H"""
    <section
      id={"group-#{@id}"}
      aria-label={"Group of #{count(@n)}"}
      class="rounded-2xl border border-line bg-white p-4 font-sans text-sm md:p-5"
    >
      <p class="mb-3 text-ink-soft">
        <b class="text-ink">{count(@n)}</b>
        <span :if={taken = when_taken(hd(@photos).captured_at)} class="ml-1">{taken}</span>
      </p>

      <div class={[
        "grid gap-4",
        if(@n == 2, do: "sm:grid-cols-2", else: "grid-cols-2 sm:grid-cols-3")
      ]}>
        <div
          :for={{photo, i} <- Enum.with_index(@visible)}
          class={["min-w-0", i == 0 && @n > 2 && "max-sm:col-span-2"]}
        >
          <div class="relative">
            <button
              type="button"
              phx-click="toggle"
              phx-value-id={photo.id}
              aria-pressed={"#{photo.id in @kept}"}
              aria-label={"Keep #{name(photo)}"}
              class={[
                "block aspect-[3/2] w-full cursor-pointer overflow-hidden rounded-xl bg-neutral-100",
                if(photo.id in @kept,
                  do: "ring-4 ring-keroppi",
                  else: "ring-1 ring-neutral-200 hover:ring-2 hover:ring-neutral-400"
                )
              ]}
            >
              <img src={photo.url} alt="" loading="lazy" class="h-full w-full object-contain" />
              <span class={[
                "absolute top-3 left-3 rounded-full px-3 py-1 text-xs font-semibold shadow-sm",
                if(photo.id in @kept, do: "bg-keroppi text-white", else: "bg-white text-ink")
              ]}>
                {if photo.id in @kept, do: "✓ Keep", else: "Reject"}
              </span>
            </button>
            <button
              type="button"
              id={"look-#{photo.id}"}
              phx-click="compare"
              phx-value-group={@id}
              phx-value-id={photo.id}
              aria-label={"Look closer at #{name(photo)}"}
              class="absolute right-1.5 bottom-1.5 rounded-full sm:right-3 sm:bottom-3 bg-neutral-900/75 px-3 py-1.5 text-xs text-white transition-colors hover:bg-neutral-900"
            >
              Look closer
            </button>
          </div>
          <p :if={i == 0} class="mt-3 flex gap-2">
            <Layouts.bow class="mt-0.5 h-4 w-6 shrink-0" />
            <span><b>Suggested.</b> {reason(@show, @photos)}</span>
          </p>
          <p class="mt-2 truncate text-xs text-ink-soft" title={name(photo)}>{name(photo)}</p>
          <p class="text-xs text-ink-soft">
            <span :if={photo.user_rating} class="mr-1 text-ink">
              {String.duplicate("★", photo.user_rating)}<span class="sr-only"> stars</span>
            </span>
            {Enum.join(@strengths[photo.id] || [], " · ")}
          </p>
        </div>
      </div>

      <button
        :if={@n > length(@visible)}
        type="button"
        phx-click="expand"
        phx-value-group={@id}
        class={["mt-4", pill()]}
      >
        Show {@n - length(@visible)} more
      </button>

      <div class="mt-5 flex flex-wrap items-center gap-x-4 gap-y-3">
        <button
          type="button"
          phx-click="decide"
          phx-value-group={@id}
          class="rounded-full bg-kitty px-6 py-3 font-semibold transition hover:brightness-95"
        >
          {decide_label(length(@kept), @rejected)}
        </button>
        <span class="text-ink-soft">{fate(length(@kept), @rejected)}</span>
        <button
          type="button"
          phx-click="dismiss"
          phx-value-group={@id}
          title="Keep them all and take this group off the list"
          class="rounded-full px-4 py-3 text-ink-soft transition-colors hover:bg-kitty-soft hover:text-ink sm:ml-auto"
        >
          {if @show == :bursts, do: "These aren't a burst", else: "These aren't copies"}
        </button>
      </div>
    </section>
    """
  end

  # ── close comparison ─────────────────────────────────────────────────────

  # Neutral gray like the gallery's photo viewer: color next to a photo changes
  # how it looks.
  defp compare(%{photos: photos} = assigns) do
    kept = ids(kept(assigns.choices, photos))
    find = fn id -> Enum.find(Enum.with_index(photos, 1), fn {photo, _} -> photo.id == id end) end

    assigns =
      assign(assigns,
        kept: kept,
        rejected: length(photos) - length(kept),
        active: find.(assigns.active),
        other: find.(assigns.other)
      )

    ~H"""
    <div
      id="compare"
      role="dialog"
      aria-modal="true"
      aria-label="Compare photos"
      phx-hook=".Compare"
      phx-remove={JS.focus(to: "#look-#{elem(@active, 0).id}")}
      data-zoom={@zoom}
      class="fixed inset-0 z-50 bg-neutral-900 font-sans text-sm text-neutral-200"
    >
      <style>
        body { overflow: hidden }
      </style>
      <.focus_wrap id="compare-focus" class="flex h-full flex-col">
        <div class="flex flex-wrap items-center gap-x-4 gap-y-2 px-5 py-3">
          <p class="mr-auto text-white">
            Photo {elem(@active, 1)} of {length(@photos)}
          </p>
          <div class="flex items-center gap-1" role="group" aria-label="Magnifier">
            <span class="mr-1 text-xs text-neutral-400">Magnifier</span>
            <button
              :for={zoom <- [2, 3, 4]}
              phx-click="zoom"
              phx-value-zoom={zoom}
              aria-pressed={"#{zoom == @zoom}"}
              class={[
                "rounded-full px-3 py-2 transition-colors",
                if(zoom == @zoom, do: "bg-white text-neutral-900", else: "hover:bg-white/20")
              ]}
            >
              {zoom}×
            </button>
          </div>
          <button phx-click="compare_key" phx-value-key="s" class={viewer_button()}>
            {if @side, do: "One at a time", else: "Side by side"}
          </button>
          <button phx-click="compare_key" phx-value-key="Escape" class={viewer_button()}>
            Close
          </button>
        </div>

        <div
          data-stage
          class={[
            "grid min-h-0 flex-1 touch-none gap-2 px-5",
            @side && "grid-rows-2 sm:grid-cols-2 sm:grid-rows-1"
          ]}
        >
          <div
            :for={
              {{photo, _}, i} <- Enum.with_index(if @side, do: [@active, @other], else: [@active])
            }
            data-pane
            class="relative min-h-0 min-w-0 cursor-crosshair overflow-hidden"
          >
            <img
              src={photo.url}
              alt={name(photo)}
              draggable="false"
              class="absolute inset-0 h-full w-full object-contain"
            />
            <div
              id={"magnifier-#{i}"}
              data-magnifier
              phx-update="ignore"
              hidden
              class="pointer-events-none absolute size-40 rounded-full bg-neutral-900 bg-no-repeat shadow-xl ring-2 ring-white sm:size-56"
            >
            </div>
          </div>
        </div>

        <div class="grid grid-cols-2 gap-4 px-5 pt-3">
          <.details
            :for={{photo, against} <- [{@active, @other}, {@other, @active}]}
            photo={photo}
            against={elem(against, 0)}
            kept={elem(photo, 0).id in @kept}
          />
        </div>

        <div class="flex gap-2 overflow-x-auto px-5 pt-3 pb-1 sm:justify-center">
          <button
            :for={{photo, i} <- Enum.with_index(@photos, 1)}
            phx-click="look_at"
            phx-value-id={photo.id}
            data-thumb={photo.id}
            aria-label={"Look at photo #{i}"}
            class={[
              "relative h-14 w-20 shrink-0 overflow-hidden rounded-lg ring-2 ring-inset",
              photo.id != elem(@active, 0).id && "opacity-60 hover:opacity-100"
            ]}
          >
            <img src={photo.url} alt="" draggable="false" class="h-full w-full object-cover" />
            <span class={[
              "absolute inset-0 rounded-lg border-2",
              cond do
                photo.id == elem(@active, 0).id -> "border-white"
                photo.id == elem(@other, 0).id -> "border-dashed border-white"
                true -> "border-transparent"
              end
            ]}>
            </span>
            <span class="absolute bottom-1 left-1 rounded-full bg-black/70 px-1.5 text-xs text-white">
              {i}{if photo.id in @kept, do: " ✓"}
            </span>
          </button>
        </div>

        <div class="flex flex-wrap items-center justify-center gap-x-3 gap-y-2 px-5 py-3">
          <button phx-click="compare_key" phx-value-key="ArrowLeft" class={viewer_button()}>
            ← Previous
          </button>
          <button phx-click="compare_key" phx-value-key="f" class={viewer_button()}>
            Switch to {elem(@other, 1)}
          </button>
          <button
            phx-click="compare_key"
            phx-value-key="k"
            aria-pressed={"#{elem(@active, 0).id in @kept}"}
            class={viewer_button()}
          >
            {if elem(@active, 0).id in @kept, do: "✓ Keeping", else: "Keep"} {elem(@active, 1)}
          </button>
          <button phx-click="compare_key" phx-value-key="x" class={viewer_button()}>
            Reject {elem(@active, 1)} now
          </button>
          <button phx-click="compare_key" phx-value-key="ArrowRight" class={viewer_button()}>
            Next →
          </button>
          <button
            phx-click="decide"
            phx-value-group={@group}
            class="shrink-0 rounded-full bg-kitty px-5 py-2 font-semibold text-ink transition hover:brightness-95"
          >
            {decide_label(length(@kept), @rejected)}
          </button>
          <span
            :if={@last && Map.has_key?(@last.groups, @group)}
            id="compare-undo"
            role="status"
            class="flex items-center gap-2"
          >
            {@last.text}
            <button phx-click="undo" class="px-2 py-2 text-white underline">Undo</button>
          </span>
        </div>
        <p class="hidden px-5 pb-3 text-center text-xs text-neutral-400 md:block">
          Point at a photo to magnify it. Keys: ← → to move, Space to switch between the two, S side
          by side, K keep, X reject now, Esc close. Shift-click a small photo to compare with it.
        </p>
      </.focus_wrap>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".Compare">
        const KEYS = ["Escape", "ArrowLeft", "ArrowRight", " ", "f", "s", "k", "x"]

        export default {
          mounted() {
            this.onKey = e => {
              const key = e.key.length === 1 ? e.key.toLowerCase() : e.key
              if (!KEYS.includes(key) || e.metaKey || e.ctrlKey || e.altKey) return
              e.preventDefault()
              // Holding X down must not reject the whole group.
              if (e.repeat && !key.startsWith("Arrow")) return
              this.pushEvent("compare_key", {key})
            }
            window.addEventListener("keydown", this.onKey)

            // Capture, to get there before the thumbnail's own phx-click.
            this.el.addEventListener("click", e => {
              const thumb = e.shiftKey && e.target.closest("[data-thumb]")
              if (!thumb) return
              e.preventDefault()
              e.stopImmediatePropagation()
              this.pushEvent("compare_with", {id: thumb.dataset.thumb})
            }, true)

            const stage = this.el.querySelector("[data-stage]")
            const point = e => {
              const pane = e.target.closest("[data-pane]")
              const box = pane && this.photoBox(pane)
              const x = box && (e.clientX - box.left) / box.width
              const y = box && (e.clientY - box.top) / box.height
              const inside = box && x >= 0 && x <= 1 && y >= 0 && y <= 1
              // Above a finger, which would cover it.
              this.at = inside ? {x, y, lift: e.pointerType === "touch" ? 110 : 0} : null
              this.magnify()
            }
            const leave = () => { this.at = null; this.magnify() }
            stage.addEventListener("pointermove", point)
            stage.addEventListener("pointerdown", point)
            stage.addEventListener("pointerleave", leave)
            stage.addEventListener("pointercancel", leave)
          },
          updated() { this.magnify() },
          destroyed() { window.removeEventListener("keydown", this.onKey) },

          // Where the photo itself is on screen, without the bars around it.
          photoBox(pane) {
            const img = pane.querySelector("img")
            if (!img.naturalWidth) return null
            const r = pane.getBoundingClientRect()
            const fit = Math.min(r.width / img.naturalWidth, r.height / img.naturalHeight)
            const width = img.naturalWidth * fit, height = img.naturalHeight * fit
            return {
              left: r.left + (r.width - width) / 2, top: r.top + (r.height - height) / 2,
              width, height, pane: r, src: img.currentSrc
            }
          },

          // The same spot in both photos when they're side by side.
          magnify() {
            const zoom = Number(this.el.dataset.zoom)
            for (const pane of this.el.querySelectorAll("[data-pane]")) {
              const glass = pane.querySelector("[data-magnifier]")
              const box = this.at && this.photoBox(pane)
              glass.hidden = !box
              if (!box) continue
              const {x, y, lift} = this.at
              const half = glass.offsetWidth / 2
              Object.assign(glass.style, {
                left: `${box.left - box.pane.left + x * box.width - half}px`,
                top: `${box.top - box.pane.top + y * box.height - half - lift}px`,
                backgroundImage: `url("${box.src}")`,
                backgroundSize: `${box.width * zoom}px ${box.height * zoom}px`,
                backgroundPosition:
                  `${half - x * box.width * zoom}px ${half - y * box.height * zoom}px`
              })
            }
          }
        }
      </script>
    </div>
    """
  end

  defp details(%{photo: {photo, number}} = assigns) do
    scores =
      for {key, label, _} <- @scores, value = Map.get(photo, key) do
        {label, value, value > (Map.get(assigns.against, key) || value)}
      end

    assigns = assign(assigns, photo: photo, number: number, scores: scores)

    ~H"""
    <div class="min-w-0 text-xs text-neutral-400">
      <p class="truncate">
        <b class="mr-1 text-sm text-white">{@number}</b>
        <span class="text-neutral-200">{if @kept, do: "✓ Keep", else: "Reject"}</span>
        · {name(@photo)}<span :if={at = time(@photo.captured_at)}> · {at}</span>
      </p>
      <p class="mt-1 flex flex-wrap gap-x-4 gap-y-1">
        <span :if={@photo.user_rating} class="text-purin">
          {String.duplicate("★", @photo.user_rating)}
        </span>
        <span :for={{label, value, better} <- @scores} class={better && "font-semibold text-white"}>
          {label} {value}{if better, do: " ▲"}
        </span>
      </p>
    </div>
    """
  end

  defp viewer_button,
    do: "shrink-0 rounded-full bg-white/10 px-4 py-2 transition-colors hover:bg-white/20"
end
