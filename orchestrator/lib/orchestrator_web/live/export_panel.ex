defmodule OrchestratorWeb.ExportPanel do
  @moduledoc """
  The export window, and how the export is going, for any page with photos.

  The page gives:

    * `:name` and `:scope`, for `Orchestrator.Originals.start/4`
    * `:collection`, if it's one. It starts with the choices that suit its type,
      remembers what's changed, and exports a sheet of its details
    * `:open`, and gets `:close_export` when the window is done with

  Pages call `subscribe/0` when they mount and `handle_message/2` for messages
  they don't know.
  """

  use OrchestratorWeb, :live_component

  alias Orchestrator.{Collections, Facet, FolderPicker, Originals, OriginalsFinder}
  alias Orchestrator.Collections.{Export, Sheet}

  def subscribe do
    Originals.subscribe()
    OriginalsFinder.subscribe()
  end

  @doc "Pass on what the exports say. Returns the socket."
  def handle_message({:originals, export}, socket) do
    send_update(__MODULE__, id: "export", export: export)
    socket
  end

  def handle_message({:originals_finder, search}, socket) do
    send_update(__MODULE__, id: "export", search: search)
    socket
  end

  def handle_message(_, socket), do: socket

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     assign(socket,
       open: false,
       collection: nil,
       folder: "",
       own: nil,
       error: nil,
       check: nil,
       export: Originals.status(),
       search: OriginalsFinder.status(),
       can_browse: FolderPicker.available?()
     )}
  end

  @impl Phoenix.LiveComponent
  def update(%{export: export}, socket), do: {:ok, assign(socket, :export, export)}

  def update(%{search: search}, socket) do
    socket = assign(socket, :search, search)
    finished? = search && search.state not in [:looking, :matching]
    {:ok, if(finished? && socket.assigns.open, do: check(socket), else: socket)}
  end

  def update(assigns, socket) do
    opening? = assigns.open and not socket.assigns.open
    socket = assign(socket, assigns)
    {:ok, if(opening?, do: socket |> assign(own: nil, error: nil) |> check(), else: socket)}
  end

  defp choices(%{collection: %{} = collection}), do: Collections.export(collection)
  defp choices(%{own: own}), do: Facet.cascade(Export, [own])

  defp check(socket) do
    %{scope: scope} = socket.assigns
    choices = choices(socket.assigns)

    socket
    |> assign(:check, nil)
    |> start_async(:check, fn -> Originals.check(scope, choices) end)
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", params, socket) do
    socket = assign(socket, folder: params["folder"] || socket.assigns.folder, error: nil)
    {:noreply, if(params["export"], do: choose(socket, params["export"]), else: socket)}
  end

  def handle_event("browse", %{"for" => purpose}, socket) when purpose in ["export", "find"] do
    prompt =
      if purpose == "export",
        do: "Choose where to put the photos",
        else: "Choose the folder or drive with your original photos"

    {:noreply, start_async(socket, {:browse, purpose}, fn -> FolderPicker.pick(prompt) end)}
  end

  def handle_event("export", params, socket) do
    socket = assign(socket, :folder, String.trim(params["folder"] || socket.assigns.folder))
    %{name: name, scope: scope, folder: folder, collection: collection} = socket.assigns
    # As it is now, in case it was changed since the page opened.
    sheet = collection && Sheet.new(collection, Collections.items(collection))

    case Originals.start(name, scope, folder, export: choices(socket.assigns), sheet: sheet) do
      :ok ->
        send(self(), :close_export)
        {:noreply, assign(socket, :error, nil)}

      {:error, reason} ->
        {:noreply, assign(socket, :error, error(reason))}
    end
  end

  def handle_event("find", %{"folder" => folder}, socket), do: {:noreply, find(socket, folder)}

  def handle_event("close", _params, socket) do
    send(self(), :close_export)
    {:noreply, socket}
  end

  def handle_event("stop", _params, socket) do
    Originals.stop()
    {:noreply, socket}
  end

  def handle_event("dismiss", _params, socket) do
    Originals.dismiss()
    {:noreply, socket}
  end

  def handle_event("stop_search", _params, socket) do
    OriginalsFinder.stop()
    {:noreply, socket}
  end

  def handle_event("dismiss_search", _params, socket) do
    OriginalsFinder.dismiss()
    {:noreply, socket}
  end

  def handle_event("show", _params, socket),
    do: {:noreply, start_async(socket, :show, fn -> Originals.open_folder() end)}

  defp choose(%{assigns: %{collection: %{} = collection}} = socket, attrs) do
    case Collections.set_export(collection, attrs) do
      {:ok, collection} ->
        send(self(), {:collection_changed, collection})
        socket |> assign(:collection, collection) |> check()

      {:error, _} ->
        socket
    end
  end

  defp choose(socket, attrs) do
    case Facet.change(Export, socket.assigns.own, attrs) do
      {:ok, own} -> socket |> assign(:own, own) |> check()
      {:error, _} -> socket
    end
  end

  defp find(socket, folder) do
    case OriginalsFinder.start(String.trim(folder)) do
      :ok -> assign(socket, :error, nil)
      {:error, reason} -> assign(socket, :error, error(reason))
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(:check, {:ok, check}, socket), do: {:noreply, assign(socket, :check, check)}
  def handle_async(:check, _, socket), do: {:noreply, socket}

  def handle_async({:browse, "export"}, {:ok, {:ok, folder}}, socket),
    do: {:noreply, assign(socket, folder: folder, error: nil)}

  def handle_async({:browse, "find"}, {:ok, {:ok, folder}}, socket),
    do: {:noreply, find(socket, folder)}

  def handle_async({:browse, _}, {:ok, :cancelled}, socket), do: {:noreply, socket}

  def handle_async({:browse, _}, _, socket) do
    error = "The folder window didn't open. Paste the folder's path instead."
    {:noreply, assign(socket, :error, error)}
  end

  def handle_async(:show, {:ok, :ok}, socket), do: {:noreply, socket}

  def handle_async(:show, _, socket) do
    send(self(), {:export_note, "Couldn't open the folder. It may have been moved."})
    {:noreply, socket}
  end

  defp error(:no_folder), do: "That folder doesn't exist. Choose another one."
  defp error(:cant_write), do: "Fineshyt isn't allowed to write to that folder. Choose another."
  defp error(:no_photos), do: "None of these photos have 4 stars or more."
  defp error(:busy), do: "That's still running from before. Wait for it, or stop it first."

  defp failure(:eacces), do: "no permission to read it or to write to that folder"
  defp failure(:erofs), do: "that folder is read-only"
  defp failure(:efbig), do: "too big for that drive's format"
  defp failure(:incomplete), do: "the copy came out incomplete"
  defp failure(reason), do: reason |> :file.format_error() |> to_string()

  defp photos(1), do: "1 photo"
  defp photos(n), do: "#{n} photos"

  defp searching?(search), do: search != nil and search.state in [:looking, :matching]

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, :choices, choices(assigns))

    ~H"""
    <div id={@id}>
      <div
        :if={@open}
        id="export-window"
        class="fixed inset-0 z-[60] overflow-y-auto bg-ink/40 p-4 font-sans text-sm text-ink md:p-10"
        phx-window-keydown="close"
        phx-key="Escape"
        phx-target={@myself}
      >
        <.focus_wrap
          id="export-focus"
          role="dialog"
          aria-modal="true"
          aria-label="Export"
          phx-click-away="close"
          phx-target={@myself}
          class="mx-auto max-w-2xl rounded-3xl bg-paper p-6 shadow-2xl md:p-8"
        >
          <div class="flex items-start justify-between gap-4">
            <h2 class="break-words font-serif text-3xl font-black tracking-tight">
              Export “{@name}”
            </h2>
            <button
              type="button"
              phx-click="close"
              phx-target={@myself}
              class="shrink-0 rounded-full border border-line bg-white px-4 py-2 hover:bg-kitty-soft"
            >
              Close
            </button>
          </div>

          <form
            id="export-form"
            phx-target={@myself}
            phx-change="change"
            phx-submit="export"
            class="mt-6 space-y-6"
          >
            <fieldset>
              <legend class="mb-2 font-semibold">What do you need?</legend>
              <div class="grid gap-3 sm:grid-cols-2">
                <label
                  :for={
                    {value, title, about} <- [
                      {:originals, "Originals",
                       "Full quality, for printing and editing. Needs the drive they're on."},
                      {:jpegs, "Small JPEGs", "1440 pixels, for the web and email. Always available."}
                    ]
                  }
                  class="flex cursor-pointer gap-3 rounded-2xl border border-line bg-white px-4 py-3 has-checked:border-kitty has-checked:bg-kitty-soft"
                >
                  <input
                    type="radio"
                    name="export[files]"
                    value={value}
                    checked={@choices.files == value}
                    class="mt-0.5 accent-ink"
                  />
                  <span>
                    <b class="block">{title}</b>
                    <span class="text-xs text-ink-soft">{about}</span>
                  </span>
                </label>
              </div>
            </fieldset>

            <div class="flex flex-wrap items-center gap-x-8 gap-y-3">
              <label class="flex items-center gap-3">
                <span class="font-semibold">Which</span>
                <select
                  name="export[stars]"
                  class="rounded-full border border-line bg-white py-2 pr-9 pl-4 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
                >
                  {Phoenix.HTML.Form.options_for_select(
                    [{"All of them", :any}, {"4 stars and up", :four}],
                    @choices.stars
                  )}
                </select>
              </label>
              <label class="flex cursor-pointer items-center gap-2">
                <input type="hidden" name="export[numbered]" value="false" />
                <input
                  type="checkbox"
                  name="export[numbered]"
                  value="true"
                  checked={@choices.numbered}
                  class="size-4 accent-kitty"
                /> Number the files, to keep them in order
              </label>
            </div>

            <.readiness
              check={@check}
              files={@choices.files}
              search={@search}
              can_browse={@can_browse}
              target={@myself}
            />

            <div>
              <label for="export-folder" class="mb-2 block font-semibold">Where to</label>
              <div class="flex flex-wrap gap-3">
                <input
                  id="export-folder"
                  type="text"
                  name="folder"
                  value={@folder}
                  autocomplete="off"
                  placeholder="Choose a folder"
                  class="min-w-0 flex-1 rounded-full border border-line bg-white px-5 py-3 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty"
                />
                <button
                  :if={@can_browse}
                  type="button"
                  phx-click="browse"
                  phx-value-for="export"
                  phx-target={@myself}
                  class="rounded-full border border-line bg-white px-6 py-3 hover:bg-kitty-soft"
                >
                  Browse
                </button>
              </div>
              <p :if={@folder != ""} class="mt-2 break-all text-ink-soft">
                They'll be in {Originals.target(@folder, @name)}
              </p>
            </div>

            <p :if={@error} role="alert" class="text-[#a3324f]">{@error}</p>

            <div class="flex flex-wrap items-center gap-4">
              <button
                type="submit"
                disabled={String.trim(@folder) == "" or (@check != nil and @check.ready == 0)}
                class="rounded-full bg-kitty px-8 py-3 text-base font-bold transition-colors hover:bg-[#ff9fb6] disabled:cursor-not-allowed disabled:opacity-40"
              >
                Export {@check && @check.ready > 0 && photos(@check.ready)}
              </button>
              <span class="text-ink-soft">
                <span :if={@collection && Sheet.new(@collection, [])}>
                  Comes with a spreadsheet of the details.
                </span>
                Nothing is overwritten.
              </span>
            </div>
          </form>
        </.focus_wrap>
      </div>

      <div
        :if={@export || @search}
        class="fixed right-4 bottom-4 left-4 z-50 space-y-3 font-sans text-sm text-ink sm:left-auto sm:w-96"
      >
        <.search :if={@search} search={@search} target={@myself} />
        <.status :if={@export} export={@export} target={@myself} />
      </div>
    </div>
    """
  end

  attr :check, :map, required: true
  attr :files, :atom, required: true
  attr :search, :map, required: true
  attr :can_browse, :boolean, required: true
  attr :target, :any, required: true

  # Says what's wrong before the export instead of after it.
  defp readiness(assigns) do
    ~H"""
    <div
      id="export-check"
      class={[
        "rounded-2xl px-5 py-4",
        if(@check && @check.ready < @check.total, do: "bg-purin-soft", else: "bg-cinna-soft")
      ]}
    >
      <p :if={!@check}>Checking the files…</p>
      <p :if={@check && @check.total == 0}>No photos match.</p>
      <p :if={@check && @check.total > 0 && @check.ready == @check.total}>
        <b>Ready.</b> All {photos(@check.total)} can be exported.
      </p>
      <div :if={@check && @check.ready < @check.total} class="space-y-2">
        <p>
          <b>{@check.ready} of {photos(@check.total)} can be exported right now.</b>
        </p>
        <p :if={@check.away > 0}>
          {photos(@check.away)} can't be reached. Plug in the drive they're on, then open this again.
          If you've moved them, find them below.
        </p>
        <p :if={@check.unknown > 0}>
          Fineshyt doesn't know where the {if @check.unknown == 1, do: "original", else: "originals"} of {photos(
            @check.unknown
          )} {if @check.unknown == 1, do: "is", else: "are"}. They were imported before it kept track.
        </p>
        <p :if={@files == :originals and searching?(@search)}>
          Looking for them now. This updates when it's done.
        </p>
        <button
          :if={@files == :originals and @can_browse and !searching?(@search)}
          type="button"
          phx-click="browse"
          phx-value-for="find"
          phx-target={@target}
          class="rounded-full border border-line bg-white px-5 py-2 font-semibold hover:bg-kitty-soft"
        >
          Find originals
        </button>
        <p :if={@files == :originals and @can_browse and !searching?(@search)} class="text-ink-soft">
          Choose the folder or drive they're on. Fineshyt matches your whole library by name and
          date, so you only do this once.
        </p>
      </div>
    </div>
    """
  end

  attr :search, :map, required: true
  attr :target, :any, required: true

  defp search(assigns) do
    done = assigns.search.found + assigns.search.unsure + assigns.search.not_found
    assigns = assign(assigns, done: done)

    ~H"""
    <section id="search-status" class="rounded-2xl border border-line bg-white p-5 shadow-xl">
      <div class="flex items-start justify-between gap-4">
        <p role="status" class="font-semibold">
          <%= case @search.state do %>
            <% :looking -> %>
              Looking through the folder…
            <% :matching -> %>
              Matching photos: {@done} of {@search.total}
            <% :done -> %>
              Found {@search.found} of {photos(@search.total)}
            <% :stopped -> %>
              Stopped looking for originals
            <% :not_ready -> %>
              The AI part of Fineshyt is still starting. Try again in a minute.
            <% :crashed -> %>
              Something went wrong looking for originals.
          <% end %>
        </p>
        <.card_button
          label={if searching?(@search), do: "Stop", else: "Close"}
          event={if searching?(@search), do: "stop_search", else: "dismiss_search"}
          target={@target}
        />
      </div>
      <.bar :if={@search.state == :matching} done={@done} total={@search.total} />
      <div :if={@search.state in [:done, :stopped]} class="mt-2 space-y-1 text-ink-soft">
        <p :if={@search.state == :stopped}>{photos(@search.found)} found so far.</p>
        <p :if={@search.unsure > 0}>
          {photos(@search.unsure)} could be more than one file, so {if @search.unsure == 1,
            do: "it was",
            else: "they were"} left alone.
        </p>
        <p :if={@search.not_found > 0}>{photos(@search.not_found)} aren't in that folder.</p>
      </div>
    </section>
    """
  end

  attr :export, :map, required: true
  attr :target, :any, required: true

  defp status(assigns) do
    export = assigns.export
    done = export.copied + export.already_there + length(export.missing) + length(export.failed)
    assigns = assign(assigns, done: done)

    ~H"""
    <section id="export-status" class="rounded-2xl border border-line bg-white p-5 shadow-xl">
      <div class="flex items-start justify-between gap-4">
        <p role="status" class="min-w-0 break-words font-semibold">
          <%= case @export.state do %>
            <% :running -> %>
              Exporting “{@export.name}”: {@done} of {@export.total}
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
        <.card_button
          label={if @export.state == :running, do: "Stop", else: "Close"}
          event={if @export.state == :running, do: "stop", else: "dismiss"}
          target={@target}
        />
      </div>
      <.bar :if={@export.state == :running} done={@done} total={@export.total} />
      <p class="mt-2 text-ink-soft">
        {photos(@export.copied)} exported{if @export.already_there > 0,
          do: ", #{@export.already_there} already there"}.
      </p>
      <div :if={@export.missing != []} class="mt-3">
        <p class="font-semibold">{photos(length(@export.missing))} couldn't be found</p>
        <p class="mt-1 max-h-24 overflow-y-auto break-words text-ink-soft">
          {Enum.join(@export.missing, ", ")}
        </p>
      </div>
      <div :if={@export.failed != []} class="mt-3">
        <p class="font-semibold">{photos(length(@export.failed))} couldn't be copied</p>
        <ul class="mt-1 max-h-24 overflow-y-auto text-ink-soft">
          <li :for={{name, reason} <- @export.failed}>{name}: {failure(reason)}</li>
        </ul>
      </div>
      <button
        :if={@export.state != :running and @export.copied + @export.already_there > 0}
        type="button"
        phx-click="show"
        phx-target={@target}
        class="mt-4 rounded-full bg-kitty px-5 py-2 font-semibold transition hover:brightness-95"
      >
        Open the folder
      </button>
    </section>
    """
  end

  attr :done, :integer, required: true
  attr :total, :integer, required: true

  defp bar(assigns) do
    ~H"""
    <div class="mt-3 h-3 overflow-hidden rounded-full bg-kitty-soft">
      <div
        class="h-full rounded-full bg-kitty transition-[width]"
        style={"width: #{round(@done * 100 / max(@total, 1))}%"}
      >
      </div>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :event, :string, required: true
  attr :target, :any, required: true

  defp card_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-click={@event}
      phx-target={@target}
      class="shrink-0 rounded-full border border-line px-4 py-1.5 transition-colors hover:bg-kitty-soft"
    >
      {@label}
    </button>
    """
  end
end
