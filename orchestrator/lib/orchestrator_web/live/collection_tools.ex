defmodule OrchestratorWeb.CollectionTools do
  @moduledoc "How a collection's photos look with each of its type's tools."

  use OrchestratorWeb, :html

  alias Orchestrator.Collections.Print
  alias Orchestrator.Photos.Original

  @frame_colors %{black: "#1d1a1b", white: "#f6f4f0", oak: "#c79a63", walnut: "#5b3b27"}
  # The tallest or widest piece is this many pixels; the rest are to scale.
  @largest 300

  @doc "Pixels per inch that make the largest of these `{print, landscape?}` fit."
  def scale([]), do: 1

  def scale(prints) do
    longest =
      prints
      |> Enum.map(fn {print, landscape?} ->
        size = Print.measure(print, landscape?)
        max(size.outer_width, size.outer_height)
      end)
      |> Enum.max()

    @largest / longest
  end

  attr :photo, :map, required: true
  attr :print, :map, required: true
  attr :landscape, :boolean, required: true
  attr :scale, :float, required: true

  @doc "A photo as it would look printed and framed. Drawn in inches."
  def framed(assigns) do
    size = Print.measure(assigns.print, assigns.landscape)
    assigns = assign(assigns, size: size, color: @frame_colors[assigns.print.frame])

    ~H"""
    <svg
      viewBox={"0 0 #{@size.outer_width} #{@size.outer_height}"}
      width={round(@size.outer_width * @scale)}
      height={round(@size.outer_height * @scale)}
      role="img"
      aria-label={@photo.subject || "Photo"}
      class="h-auto max-w-full drop-shadow-lg"
    >
      <rect :if={@color} width="100%" height="100%" fill={@color} />
      <rect
        :if={@print.mat > 0}
        x={@size.frame}
        y={@size.frame}
        width={@size.width + 2 * @print.mat}
        height={@size.height + 2 * @print.mat}
        fill="#fbfaf7"
      />
      <rect
        x={@size.around}
        y={@size.around}
        width={@size.width}
        height={@size.height}
        fill="#fff"
        stroke="#00000030"
        stroke-width="0.08"
      />
      <image
        href={@photo.url}
        x={@size.around}
        y={@size.around}
        width={@size.width}
        height={@size.height}
        preserveAspectRatio={"xMidYMid #{if @print.fit == :fill, do: "slice", else: "meet"}"}
      />
    </svg>
    """
  end

  attr :print, :map, required: true
  attr :original, :map, required: true
  attr :class, :any, default: nil

  @doc "How well the original holds up at the size, in a word or two."
  def quality(assigns) do
    assigns = assign(assigns, :quality, Print.quality(assigns.print, assigns.original))

    ~H"""
    <span class={["inline-flex items-center gap-1.5", @class]}>
      <span
        aria-hidden="true"
        class={[
          "size-2 shrink-0 rounded-full",
          case @quality do
            :best -> "bg-[#2e7d4f]"
            :good -> "bg-[#2e7d4f]"
            :fair -> "bg-[#e0a100]"
            :low -> "bg-[#a3324f]"
            :unknown -> "border border-ink-soft"
          end
        ]}
      />
      {case @quality do
        :best -> "Best quality"
        :good -> "Good quality"
        :fair -> "Soft up close"
        :low -> "Too large for this file"
        :unknown -> "Quality unknown"
      end}
    </span>
    """
  end

  attr :print, :map, required: true
  attr :item, :map, default: nil, doc: "the photo being changed, or nil for all"
  attr :count, :integer, required: true

  @doc "The print settings of all photos, or of the one that was clicked."
  def print_form(assigns) do
    ~H"""
    <aside
      id="print-panel"
      class="rounded-3xl border border-line bg-white p-5 font-sans text-sm lg:sticky lg:top-24 lg:max-h-[calc(100dvh-7rem)] lg:overflow-y-auto"
    >
      <div :if={!@item}>
        <h2 class="text-base font-bold">
          {if @count == 1, do: "The photo", else: "All #{@count} photos"}
        </h2>
        <p :if={@count > 1} class="mt-1 text-ink-soft">Click a photo to give it its own settings.</p>
      </div>
      <div :if={@item}>
        <button type="button" phx-click="pick" phx-value-id="" class="text-ink-soft hover:text-ink">
          ← All photos
        </button>
        <div class="mt-3 flex items-center gap-3">
          <img src={@item.photo.url} alt="" class="size-14 shrink-0 rounded-lg object-cover" />
          <h2 class="line-clamp-2 min-w-0 text-base font-bold">
            {@item.photo.subject || "This photo"}
          </h2>
        </div>
        <.original_details print={@print} original={@item.photo.original} />
      </div>

      <form id="print-form" phx-change="print" phx-submit="print" class="mt-5 space-y-4">
        <label
          :for={
            {field, label} <- [
              size: "Size",
              fit: "Photo",
              paper: "Paper",
              frame: "Frame",
              mat: "Mat"
            ]
          }
          class="flex items-center justify-between gap-3"
        >
          <span class="text-ink-soft">{label}</span>
          <select
            name={"print[#{field}]"}
            class="w-48 rounded-full border border-line bg-white py-2 pr-9 pl-4 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
          >
            {Phoenix.HTML.Form.options_for_select(
              options(field, @print, @item),
              Map.fetch!(@print, field)
            )}
          </select>
        </label>
        <label class="flex items-center justify-between gap-3">
          <span class="text-ink-soft">{if @item, do: "Copies", else: "Copies of each"}</span>
          <input
            type="number"
            name="print[copies]"
            value={@print.copies}
            min="1"
            max="999"
            phx-debounce="400"
            class="w-48 rounded-full border border-line bg-white px-4 py-2 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
          />
        </label>
      </form>
      <button
        :if={@item && @item.print}
        type="button"
        phx-click="print_like_rest"
        class="mt-5 w-full rounded-full border border-line px-4 py-2.5 hover:bg-kitty-soft"
      >
        Same as the rest
      </button>
    </aside>
    """
  end

  # Sizes the file can't carry aren't offered for it.
  defp options(:size, print, %{photo: %{original: %Original{} = original}}) do
    for {label, size} <- Print.options(:size) do
      low? = Print.quality(%{print | size: size}, original) == :low
      [key: if(low?, do: label <> " (too large)", else: label), value: size, disabled: low?]
    end
  end

  defp options(field, _print, _item), do: Print.options(field)

  attr :print, :map, required: true
  attr :original, :map, required: true

  defp original_details(%{original: nil} = assigns) do
    ~H"""
    <p class="mt-3 rounded-2xl bg-purin-soft px-4 py-3">
      Fineshyt hasn't seen this photo's original, so it can't tell how large it can be printed.
    </p>
    """
  end

  defp original_details(assigns) do
    largest = Print.largest(assigns.print, assigns.original)
    assigns = assign(assigns, largest: largest, limit: Print.limit(assigns.original))

    ~H"""
    <div class="mt-3 rounded-2xl bg-cinna-soft px-4 py-3">
      <p class="font-semibold">
        <.quality print={@print} original={@original} />
      </p>
      <p class="mt-1 text-xs text-ink-soft">
        {Print.ppi(@print, @original)} pixels per inch from {Original.describe(@original)}
      </p>
      <p class="mt-2 text-xs">
        {cond do
          @largest -> "Prints well up to #{Print.size_name(@largest)}."
          @limit == :fair -> "This file is too compressed to print well."
          true -> "Too small to print well at any size."
        end}
        <span :if={@limit == :good}>
          It's a compressed {Original.format_name(@original)}, so fine detail may look a little rough.
        </span>
        <span :if={@original.format == "raw"}>Develop it to a TIFF before sending it to print.</span>
      </p>
      <button
        :if={@largest && Print.quality(@print, @original) in [:fair, :low]}
        type="button"
        phx-click="print"
        phx-value-size={@largest}
        class="mt-3 rounded-full bg-kitty px-4 py-2 text-xs font-semibold"
      >
        Use {Print.size_name(@largest)}
      </button>
    </div>
    """
  end

  attr :item, :map, required: true
  attr :type, :map, required: true
  attr :first, :boolean, required: true
  attr :last, :boolean, required: true

  @doc "What goes under a photo: its tick, place and text."
  def controls(assigns) do
    ~H"""
    <div class="mt-2 font-sans text-sm">
      <div class="flex items-center justify-between gap-2">
        <label :if={:checklist in @type.tools} class="flex cursor-pointer items-center gap-2">
          <input
            type="checkbox"
            checked={@item.done}
            phx-click="toggle_done"
            phx-value-id={@item.id}
            class="size-4 accent-kitty"
          />
          {@type.done}
        </label>
        <div :if={:arrange in @type.tools} class="flex gap-1">
          <button
            :for={
              {label, sign, step, off} <- [{"Earlier", "←", -1, @first}, {"Later", "→", 1, @last}]
            }
            type="button"
            phx-click="move"
            phx-value-id={@item.id}
            phx-value-step={step}
            disabled={off}
            aria-label={label}
            title={label}
            class="rounded-full border border-line bg-white px-3 py-1 hover:bg-kitty-soft disabled:opacity-30"
          >
            {sign}
          </button>
        </div>
        <button
          type="button"
          phx-click="remove"
          phx-value-id={@item.photo.id}
          class="ml-auto rounded-full px-3 py-1 text-xs text-ink-soft hover:bg-kitty-soft hover:text-ink"
        >
          Take out
        </button>
      </div>
      <form
        :if={:caption in @type.tools}
        id={"caption-#{@item.id}"}
        phx-change="caption"
        phx-submit="caption"
      >
        <input type="hidden" name="item" value={@item.id} />
        <textarea
          name="caption"
          rows="2"
          maxlength="2000"
          phx-debounce="600"
          aria-label={@type.caption}
          placeholder={@type.caption}
          class="mt-2 w-full rounded-xl border border-line bg-white px-3 py-2 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
        >{@item.caption}</textarea>
      </form>
    </div>
    """
  end
end
