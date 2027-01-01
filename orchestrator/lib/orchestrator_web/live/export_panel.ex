defmodule OrchestratorWeb.ExportPanel do
  @moduledoc """
  Exporting originals, for the pages that show a set of photos.

  The page gives `:name` and `:scope` for `Orchestrator.Originals.start/4`,
  and maybe a `:sheet`,
  keeps `:export` up to date from its messages, and shows the form with
  `:open`. It gets `:export_started` when the form is done with.
  """

  use OrchestratorWeb, :live_component

  alias Orchestrator.{FolderPicker, Originals}

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     assign(socket,
       form: %{"folder" => "", "stars" => ""},
       error: nil,
       can_browse: FolderPicker.available?()
     )}
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", params, socket),
    do: {:noreply, socket |> merge_form(params) |> assign(:error, nil)}

  def handle_event("browse", _params, socket) do
    {:noreply,
     start_async(socket, :browse, fn -> FolderPicker.pick("Choose where to put the photos") end)}
  end

  def handle_event("export", params, socket) do
    socket = merge_form(socket, params)
    %{form: form, name: name, scope: scope} = socket.assigns
    stars = if form["stars"] == "4", do: "4"

    case Originals.start(
           name,
           [stars: stars] ++ scope,
           String.trim(form["folder"]),
           socket.assigns[:sheet]
         ) do
      :ok ->
        send(self(), :export_started)
        {:noreply, assign(socket, :error, nil)}

      {:error, reason} ->
        {:noreply, assign(socket, :error, error(reason))}
    end
  end

  def handle_event("stop", _params, socket) do
    Originals.stop()
    {:noreply, socket}
  end

  @impl Phoenix.LiveComponent
  def handle_async(:browse, {:ok, {:ok, folder}}, socket),
    do: {:noreply, socket |> merge_form(%{"folder" => folder}) |> assign(:error, nil)}

  def handle_async(:browse, {:ok, :cancelled}, socket), do: {:noreply, socket}

  def handle_async(:browse, _, socket) do
    error = "The folder window didn't open. Paste the folder's path instead."
    {:noreply, assign(socket, :error, error)}
  end

  defp merge_form(socket, params),
    do: update(socket, :form, &Map.merge(&1, Map.take(params, ["folder", "stars"])))

  defp error(:no_folder), do: "That folder doesn't exist. Choose another one."
  defp error(:no_photos), do: "None of these photos have 4 stars or more."
  defp error(:busy), do: "Another export is still running. Wait for it, or stop it first."

  defp failure(:eacces), do: "no permission to read it or to write to that folder"
  defp failure(:erofs), do: "that folder is read-only"
  defp failure(:efbig), do: "too big for that drive's format"
  defp failure(:incomplete), do: "the copy came out incomplete"
  defp failure(reason), do: reason |> :file.format_error() |> to_string()

  defp photos(1), do: "1 photo"
  defp photos(n), do: "#{n} photos"

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div>
      <.status :if={@export} export={@export} target={@myself} />

      <form
        :if={@open}
        id="export-form"
        phx-target={@myself}
        phx-change="change"
        phx-submit="export"
        class="mb-10 max-w-3xl rounded-3xl bg-kitty-soft p-6 font-sans text-sm"
      >
        <p>
          Copies the full-quality files from your camera to a folder, ready to edit or print.
          Your originals stay where they are.
          <span :if={assigns[:sheet]}>An order sheet goes with them.</span>
        </p>

        <fieldset class="mt-5 flex flex-wrap gap-x-6 gap-y-2">
          <legend class="mb-2 font-semibold">Which photos</legend>
          <label class="flex cursor-pointer items-center gap-2">
            <input
              type="radio"
              name="stars"
              value=""
              checked={@form["stars"] != "4"}
              class="accent-ink"
            /> All of them
          </label>
          <label class="flex cursor-pointer items-center gap-2">
            <input
              type="radio"
              name="stars"
              value="4"
              checked={@form["stars"] == "4"}
              class="accent-ink"
            /> 4 stars and up
          </label>
        </fieldset>

        <label for="export-folder" class="mt-5 mb-2 block font-semibold">Copy them to</label>
        <div class="flex flex-wrap gap-3">
          <input
            id="export-folder"
            type="text"
            name="folder"
            value={@form["folder"]}
            autocomplete="off"
            placeholder="Choose a folder"
            class="min-w-0 flex-1 rounded-full border border-line bg-white px-5 py-3 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty"
          />
          <button
            :if={@can_browse}
            type="button"
            phx-click="browse"
            phx-target={@myself}
            class="rounded-full border border-line bg-white px-6 py-3 transition-colors hover:border-kitty"
          >
            Browse
          </button>
          <button
            type="submit"
            disabled={String.trim(@form["folder"]) == ""}
            class="rounded-full bg-kitty px-6 py-3 font-semibold transition hover:brightness-95 disabled:cursor-not-allowed disabled:opacity-40"
          >
            Export
          </button>
        </div>
        <p :if={@error} role="alert" class="mt-3 text-[#a3324f]">{@error}</p>
      </form>
    </div>
    """
  end

  attr :export, :map, required: true
  attr :target, :any, required: true

  defp status(assigns) do
    export = assigns.export
    done = export.copied + export.already_there + length(export.missing) + length(export.failed)
    assigns = assign(assigns, done: done, percent: round(done * 100 / export.total))

    ~H"""
    <section
      id="export-status"
      class="mb-10 max-w-3xl rounded-3xl border border-line bg-white p-6 font-sans text-sm"
    >
      <div class="flex items-start justify-between gap-4">
        <p role="status" class="font-semibold">
          <%= case @export.state do %>
            <% :running -> %>
              Copying “{@export.name}”: {@done} of {@export.total}
            <% :done -> %>
              Finished exporting “{@export.name}”
            <% :stopped -> %>
              Stopped exporting “{@export.name}”
            <% :full -> %>
              There's no space left in that folder. Free some up, then export again to carry on.
            <% :crashed -> %>
              Something went wrong exporting “{@export.name}”. Export again to carry on.
          <% end %>
        </p>
        <button
          :if={@export.state == :running}
          type="button"
          phx-click="stop"
          phx-target={@target}
          class="shrink-0 rounded-full border border-line px-4 py-2 transition-colors hover:bg-kitty-soft"
        >
          Stop
        </button>
      </div>
      <div :if={@export.state == :running} class="mt-3 h-3 overflow-hidden rounded-full bg-kitty-soft">
        <div class="h-full rounded-full bg-kitty transition-[width]" style={"width: #{@percent}%"}>
        </div>
      </div>
      <p class="mt-2 text-ink-soft">
        {photos(@export.copied)} copied to
        <span class="select-all break-all text-ink">{@export.folder}</span><span :if={
          @export.already_there > 0
        }>, {@export.already_there} already there</span>.
      </p>
      <div :if={@export.missing != []} class="mt-4">
        <p class="font-semibold">
          {photos(length(@export.missing))} couldn't be found
        </p>
        <p class="text-ink-soft">
          Is the drive or card they came from plugged in? If so, they may have been moved.
        </p>
        <p class="mt-1 max-h-32 overflow-y-auto break-words">{Enum.join(@export.missing, ", ")}</p>
      </div>
      <div :if={@export.failed != []} class="mt-4">
        <p class="font-semibold">{photos(length(@export.failed))} couldn't be copied</p>
        <ul class="mt-1 max-h-32 overflow-y-auto">
          <li :for={{name, reason} <- @export.failed}>{name}: {failure(reason)}</li>
        </ul>
      </div>
    </section>
    """
  end
end
