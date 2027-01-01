defmodule OrchestratorWeb.CollectionTools do
  @moduledoc "How a collection's photos look with each of its type's tools."

  use OrchestratorWeb, :html

  alias Orchestrator.Collections.Print

  @frame_colors %{black: "#1d1a1b", white: "#f6f4f0", oak: "#c79a63", walnut: "#5b3b27"}
  # The tallest or widest piece is this many pixels; the rest are to scale.
  @largest 320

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
  attr :item, :map, default: nil, doc: "the photo being changed, or nil for all"

  def print_form(assigns) do
    ~H"""
    <form
      id="print-form"
      phx-change="print"
      phx-submit="print"
      class="sticky top-20 z-30 mb-8 rounded-3xl border border-line bg-white p-5 font-sans text-sm shadow-lg shadow-ink/10"
    >
      <div class="mb-4 flex flex-wrap items-center justify-between gap-3">
        <p :if={!@item}>
          <b class="mr-1">All photos.</b>
          <span class="text-ink-soft">Click one to make it different from the rest.</span>
        </p>
        <p :if={@item}>
          <b class="mr-1">Just the one you clicked.</b>
          <span class="text-ink-soft">The others stay as they are.</span>
        </p>
        <div :if={@item} class="flex gap-2">
          <button
            :if={@item.print}
            type="button"
            phx-click="print_like_rest"
            class="rounded-full border border-line px-4 py-2 hover:bg-kitty-soft"
          >
            Same as the rest
          </button>
          <button
            type="button"
            phx-click="pick"
            phx-value-id=""
            class="rounded-full bg-kitty px-4 py-2 font-semibold"
          >
            Back to all photos
          </button>
        </div>
      </div>
      <div class="flex flex-wrap gap-4">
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
          class="block"
        >
          <span class="mb-1 block text-xs text-ink-soft">{label}</span>
          <select
            name={"print[#{field}]"}
            class="rounded-full border border-line bg-white py-2 pr-9 pl-4 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
          >
            {Phoenix.HTML.Form.options_for_select(Print.options(field), Map.fetch!(@print, field))}
          </select>
        </label>
        <label class="block">
          <span class="mb-1 block text-xs text-ink-soft">
            {if @item, do: "Copies", else: "Copies of each"}
          </span>
          <input
            type="number"
            name="print[copies]"
            value={@print.copies}
            min="1"
            max="999"
            phx-debounce="400"
            class="w-24 rounded-full border border-line bg-white px-4 py-2 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
          />
        </label>
      </div>
    </form>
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
