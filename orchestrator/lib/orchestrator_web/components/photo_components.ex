defmodule OrchestratorWeb.PhotoComponents do
  @moduledoc """
  A photo in the gallery's grid, and the full-window viewer.

  Nothing covers the thumbnail: what it is and what you can do with it are
  underneath, always visible. Rarer things, like tags and deleting, are in the
  viewer's details. Both send their events to the page.
  """

  use OrchestratorWeb, :html

  alias Orchestrator.Collections.Print
  alias Orchestrator.Photos.Original

  attr :photo, :map, required: true
  attr :score, :integer, default: nil, doc: "how well it suits the person's taste, 0 to 100"
  attr :match, :boolean, default: false
  attr :selected, :boolean, default: false
  attr :choosing, :boolean, default: false, doc: "a click chooses the photo instead of opening it"
  attr :chosen_before, :boolean, default: false, doc: "it's in the collection already"

  def photo_card(assigns) do
    ~H"""
    <article
      id={"photo-#{@photo.id}"}
      tabindex="0"
      phx-keydown="photo_keydown"
      phx-value-id={@photo.id}
      class="group rounded-xl font-sans focus:outline-none focus-visible:ring-3 focus-visible:ring-kitty focus-visible:ring-offset-4"
    >
      <div class={[
        "relative aspect-square overflow-hidden rounded-xl bg-gray-100",
        @selected && "ring-4 ring-kitty"
      ]}>
        <img
          :if={@photo.url}
          src={@photo.url}
          alt={@photo.subject || "Photo"}
          loading="lazy"
          class={["h-full w-full object-cover", @chosen_before && "opacity-40"]}
        />
        <p
          :if={!@photo.url}
          class="flex h-full items-center justify-center break-all p-4 text-center text-xs text-ink-soft"
        >
          {name(@photo)}
        </p>

        <button
          :if={@choosing}
          type="button"
          phx-click="toggle_select"
          phx-value-id={@photo.id}
          disabled={@chosen_before}
          aria-pressed={to_string(@selected)}
          aria-label={"Choose #{@photo.subject || "this photo"}"}
          class="absolute inset-0 cursor-pointer hover:bg-kitty/20 disabled:cursor-default disabled:hover:bg-transparent"
        >
          <span :if={@chosen_before} class="rounded-full bg-white px-3 py-1 text-xs font-semibold">
            Already in it
          </span>
        </button>
        <button
          :if={!@choosing and @photo.url}
          type="button"
          phx-click="open_photo"
          phx-value-id={@photo.id}
          aria-label="See the full photo"
          class="absolute inset-0 cursor-zoom-in"
        >
        </button>

        <button
          :if={!@chosen_before and @photo.curation_status != "rejected"}
          type="button"
          phx-click="toggle_select"
          phx-value-id={@photo.id}
          aria-label="Select"
          aria-pressed={to_string(@selected)}
          title="Select (m)"
          class={[
            "absolute top-2 left-2 flex size-8 items-center justify-center rounded-full border-2 text-sm font-bold shadow-sm transition",
            @selected && "border-white bg-kitty text-ink",
            !@selected &&
              "border-white bg-ink/25 text-transparent hover:bg-ink/50 hover:text-white"
          ]}
        >
          ✓
        </button>

        <span
          :if={@score || @match}
          title={if @match, do: "Suits your taste", else: "How well it suits your taste, out of 100"}
          class={[
            "pointer-events-none absolute top-2 right-2 rounded-full px-2.5 py-1 text-xs font-bold tabular-nums",
            if(@match, do: "bg-kuromi text-white", else: "bg-white/90 text-ink")
          ]}
        >
          {if @match, do: "Match"} {@score}
        </span>
      </div>

      <div class="mt-2.5 px-0.5">
        <p class="truncate text-sm font-semibold" title={@photo.subject}>
          <%= case @photo.curation_status do %>
            <% "pending" -> %>
              <span class="font-normal italic text-ink-soft">describing…</span>
            <% "failed" -> %>
              <span class="font-normal italic text-ink-soft">No description</span>
              <button
                type="button"
                phx-click="retry_photo"
                phx-value-id={@photo.id}
                title={@photo.failure_reason}
                class="ml-1 underline"
              >
                Retry
              </button>
            <% _ -> %>
              {@photo.subject || name(@photo)}
          <% end %>
        </p>
        <p class="mt-0.5 truncate text-xs text-ink-soft">{details(@photo)}</p>

        <div :if={@photo.curation_status == "rejected"} class="mt-2 flex gap-2 text-xs">
          <button
            type="button"
            phx-click="restore_photo"
            phx-value-id={@photo.id}
            class="rounded-full bg-kitty px-4 py-1.5 font-semibold transition hover:brightness-95"
          >
            Restore
          </button>
          <button
            type="button"
            phx-click="delete_photo"
            phx-value-id={@photo.id}
            data-confirm="Delete this photo from Fineshyt for good? Your original file stays where it is."
            class="rounded-full px-3 py-1.5 text-red-700 hover:bg-red-50"
          >
            Delete forever
          </button>
        </div>

        <div
          :if={@photo.curation_status != "rejected"}
          class="mt-1.5 flex flex-wrap items-center gap-x-2 gap-y-1.5"
        >
          <.stars photo={@photo} />
          <button
            type="button"
            phx-click="toggle_match"
            phx-value-id={@photo.id}
            aria-pressed={to_string(@photo.manual_match || false)}
            aria-label="Pick"
            title={if @photo.manual_match, do: "One of your picks", else: "Add to your picks"}
            class={[
              "text-xl leading-none transition-colors",
              if(@photo.manual_match,
                do: "text-[#e0567c]",
                else: "text-[#cdbcc2] hover:text-[#e0567c]"
              )
            ]}
          >
            ♥
          </button>
          <button
            :if={!@choosing}
            type="button"
            phx-click="collect"
            phx-value-id={@photo.id}
            title="Add to a collection or project (c)"
            class="shrink-0 rounded-full border border-line bg-white sm:ml-auto px-3 py-1 text-xs font-semibold transition-colors hover:border-kitty hover:bg-kitty-soft"
          >
            Add to…
          </button>
        </div>
      </div>
    </article>
    """
  end

  attr :photo, :map, required: true
  attr :dark, :boolean, default: false

  # Clicking the rating it has takes it away.
  defp stars(assigns) do
    ~H"""
    <div class="flex" role="group" aria-label="Rating">
      <button
        :for={star <- 1..5}
        type="button"
        phx-click="rate"
        phx-value-id={@photo.id}
        phx-value-rating={if @photo.user_rating == star, do: 0, else: star}
        aria-label={if @photo.user_rating == star, do: "Clear rating", else: "Rate #{star}"}
        class={[
          "px-0.5 leading-none transition-colors",
          if(@dark, do: "text-2xl", else: "text-xl"),
          cond do
            (@photo.user_rating || 0) >= star and @dark -> "text-purin"
            (@photo.user_rating || 0) >= star -> "text-[#e0a100]"
            @dark -> "text-neutral-500 hover:text-purin"
            true -> "text-[#cdbcc2] hover:text-[#e0a100]"
          end
        ]}
      >
        ★
      </button>
    </div>
    """
  end

  defp name(photo), do: Path.basename(photo.file_path || "")

  defp details(photo) do
    [photo.project, kind(photo.content_type)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> case do
      [] -> name(photo)
      details -> Enum.join(details, " · ")
    end
  end

  defp kind(nil), do: nil
  defp kind(kind), do: kind |> String.replace("_", " ") |> String.capitalize()

  attr :photo, :map, required: true
  attr :zoomed, :boolean, required: true
  attr :index, :integer, required: true
  attr :count, :integer, required: true
  attr :score, :integer, default: nil
  attr :collections, :list, default: [], doc: "the ones the photo is in"
  attr :covered, :boolean, default: false, doc: "another window is on top and has the keyboard"

  def photo_viewer(assigns) do
    ~H"""
    <div
      id="photo-viewer"
      role="dialog"
      aria-modal="true"
      aria-label="Full photo"
      phx-window-keydown={!@covered && "viewer_key"}
      phx-remove={JS.focus(to: "#photo-#{@photo.id}")}
      class="fixed inset-0 z-50 bg-neutral-900 font-sans text-sm text-neutral-200"
    >
      <style>
        body { overflow: hidden }
      </style>
      <.focus_wrap id="photo-viewer-focus" class="flex h-full flex-col">
        <div class="flex items-center gap-3 px-5 py-3">
          <p class="min-w-0 flex-1 truncate text-neutral-400">{name(@photo)}</p>
          <span class="hidden shrink-0 text-xs tabular-nums text-neutral-400 sm:block">
            {@index + 1} of {@count} on this page
          </span>
          <button phx-click="toggle_zoom" class={viewer_button()}>
            {if @zoomed, do: "Fit to window", else: "Full size"}
          </button>
          <button phx-click="viewer_key" phx-value-key="Escape" class={viewer_button()}>
            Close
          </button>
        </div>

        <div class="flex min-h-0 flex-1 flex-col lg:flex-row">
          <div
            id={"photo-viewer-stage-#{@photo.id}"}
            phx-click="viewer_key"
            phx-value-key="Escape"
            class={["flex min-h-0 min-w-0 flex-1", @zoomed && "overflow-auto", !@zoomed && "px-5"]}
          >
            <img
              src={@photo.url}
              alt={@photo.subject || "Photo"}
              phx-click="toggle_zoom"
              class={[
                "m-auto",
                @zoomed && "max-w-none cursor-zoom-out",
                !@zoomed && "max-h-full max-w-full cursor-zoom-in object-contain"
              ]}
            />
          </div>
          <.viewer_details photo={@photo} score={@score} collections={@collections} />
        </div>

        <div class="flex flex-wrap items-center justify-center gap-x-5 gap-y-2 px-5 py-3">
          <button
            phx-click="viewer_key"
            phx-value-key="ArrowLeft"
            disabled={@index == 0}
            class={viewer_button()}
          >
            ← Previous
          </button>
          <.stars :if={@photo.curation_status != "rejected"} photo={@photo} dark />
          <button
            :if={@photo.curation_status != "rejected"}
            phx-click="toggle_match"
            phx-value-id={@photo.id}
            aria-pressed={to_string(@photo.manual_match || false)}
            class={[viewer_button(), @photo.manual_match && "!bg-kitty text-ink"]}
          >
            ♥ {if @photo.manual_match, do: "Picked", else: "Pick"}
          </button>
          <button
            :if={@photo.curation_status != "rejected"}
            phx-click="collect"
            phx-value-id={@photo.id}
            class={viewer_button()}
          >
            Add to…
          </button>
          <button
            :if={@photo.curation_status != "rejected"}
            phx-click="viewer_key"
            phx-value-key="x"
            class={viewer_button()}
          >
            Reject
          </button>
          <button
            phx-click="viewer_key"
            phx-value-key="ArrowRight"
            disabled={@index + 1 >= @count}
            class={viewer_button()}
          >
            Next →
          </button>
          <span class="hidden text-xs text-neutral-400 xl:inline">
            Keys: ← → to move, 1–5 to rate, c to add, x to reject, Esc to close
          </span>
        </div>
      </.focus_wrap>
    </div>
    """
  end

  attr :photo, :map, required: true
  attr :score, :integer, required: true
  attr :collections, :list, required: true

  defp viewer_details(assigns) do
    ~H"""
    <aside
      id="photo-details"
      class="max-h-48 shrink-0 space-y-5 overflow-y-auto px-5 py-4 lg:max-h-none lg:w-80 lg:border-l lg:border-white/10"
    >
      <p class="font-serif text-lg leading-snug text-white">
        {@photo.subject ||
          if(@photo.curation_status == "pending", do: "describing…", else: "No description yet")}
      </p>

      <div :for={
        {label, text} <- [{"Mood", @photo.artistic_mood}, {"Light", @photo.lighting_critique}]
      }>
        <div :if={text not in [nil, ""]}>
          <p class="text-xs text-neutral-400">{label}</p>
          <p class="mt-1 leading-relaxed">{text}</p>
        </div>
      </div>

      <dl class="grid grid-cols-2 gap-3">
        <div :for={
          {label, value, about} <- [
            {"Your taste", @score, "How well it suits what you've rated highly, out of 100"},
            {"Technical", @photo.technical_score, "Sharpness and exposure, out of 100"}
          ]
        }>
          <div :if={value} title={about}>
            <dt class="text-xs text-neutral-400">{label}</dt>
            <dd class="mt-1 text-lg font-semibold tabular-nums text-white">{value}</dd>
          </div>
        </div>
      </dl>

      <div :if={@photo.original}>
        <p class="text-xs text-neutral-400">Original</p>
        <p class="mt-1">{Original.describe(@photo.original)}</p>
        <p class="mt-1 text-neutral-400">{prints_up_to(@photo.original)}</p>
      </div>

      <div>
        <p class="text-xs text-neutral-400">Project and collections</p>
        <p class="mt-1">
          {[@photo.project | @collections] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(", ")}
          <button
            type="button"
            phx-click="collect"
            phx-value-id={@photo.id}
            class="underline hover:text-white"
          >
            {if @photo.project in [nil, ""] and @collections == [], do: "Add to one", else: "Change"}
          </button>
        </p>
      </div>

      <div>
        <p class="text-xs text-neutral-400">Tags</p>
        <div class="mt-2 flex flex-wrap gap-1.5">
          <span
            :for={tag <- @photo.suggested_tags || []}
            class="flex items-center gap-1 rounded-full bg-white/10 py-1 pr-1.5 pl-3 text-xs"
          >
            {String.downcase(tag)}
            <button
              type="button"
              phx-click="delete_tag"
              phx-value-id={@photo.id}
              phx-value-tag={tag}
              aria-label={"Remove the tag #{tag}"}
              class="rounded-full px-1 text-neutral-400 hover:text-white"
            >
              ×
            </button>
          </span>
        </div>
        <form id={"add-tag-#{@photo.id}-#{length(@photo.suggested_tags || [])}"} phx-submit="add_tag">
          <input type="hidden" name="_id" value={@photo.id} />
          <input
            type="text"
            name="tag"
            placeholder="Add a tag"
            aria-label="Add a tag"
            autocomplete="off"
            maxlength="30"
            class="mt-2 w-full rounded-full border border-white/20 bg-transparent px-4 py-2 text-sm placeholder-neutral-400 focus:border-kitty focus:outline-none"
          />
        </form>
      </div>

      <button
        type="button"
        phx-click="delete_photo"
        phx-value-id={@photo.id}
        data-confirm="Delete this photo from Fineshyt for good? Your original file stays where it is."
        class="text-xs text-neutral-400 underline hover:text-red-300"
      >
        Delete from Fineshyt
      </button>
    </aside>
    """
  end

  defp prints_up_to(original) do
    case Print.largest(struct!(Print, Print.root()), original) do
      nil -> "Too small or too compressed to print well."
      size -> "Prints well up to #{Print.size_name(size)}."
    end
  end

  defp viewer_button do
    "shrink-0 rounded-full bg-white/10 px-4 py-2 transition-colors hover:bg-white/20 disabled:opacity-30 disabled:hover:bg-white/10"
  end
end
