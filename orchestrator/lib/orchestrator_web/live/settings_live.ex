defmodule OrchestratorWeb.SettingsLive do
  @moduledoc "Settings at `/settings`: what describes photos, how hard it may work, and a test."

  use OrchestratorWeb, :live_view

  alias Orchestrator.{AiWorker, Hardware}

  @refresh_ms 2_000

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if connected?(socket), do: :timer.send_interval(@refresh_ms, :refresh)
    saved = Hardware.settings()

    {:ok,
     assign(socket,
       page_title: "Settings",
       hardware: Hardware.info(),
       saved: saved,
       chosen: saved,
       test: nil
     )}
  end

  @impl Phoenix.LiveView
  def handle_info(:refresh, socket), do: {:noreply, assign(socket, :hardware, Hardware.info())}

  @impl Phoenix.LiveView
  def handle_event("choose", params, socket) do
    chosen = Map.merge(socket.assigns.chosen, Map.take(params, ["run_on", "effort"]))
    {:noreply, assign(socket, :chosen, chosen)}
  end

  def handle_event("save", _params, socket) do
    case Hardware.save(socket.assigns.chosen) do
      :ok ->
        {:noreply,
         socket
         |> assign(saved: socket.assigns.chosen, test: nil)
         |> put_flash(:info, "Saved. The AI is restarting, which can take a minute.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Couldn't save your settings. Please try again.")}
    end
  end

  def handle_event("test", _params, socket) do
    {:noreply, socket |> assign(:test, :running) |> start_async(:test, &describe_sample/0)}
  end

  @impl Phoenix.LiveView
  def handle_async(:test, {:ok, result}, socket), do: {:noreply, assign(socket, :test, result)}
  def handle_async(:test, {:exit, _}, socket), do: {:noreply, assign(socket, :test, :failed)}

  defp describe_sample do
    sample = File.read!(Application.app_dir(:orchestrator, "priv/sample.jpg"))
    start = System.monotonic_time(:millisecond)

    response =
      Req.post(AiWorker.url("/api/v1/curate"),
        form_multipart: [file: {sample, filename: "sample.jpg", content_type: "image/jpeg"}],
        receive_timeout: 300_000
      )

    seconds = max(round((System.monotonic_time(:millisecond) - start) / 1000), 1)

    cond do
      AiWorker.down?(response) ->
        :starting

      match?({:ok, %{status: 200}}, response) ->
        {:works, seconds, elem(response, 1).body["subject"]}

      true ->
        :failed
    end
  end

  # What a card can do for us, in words.
  defp card_note(%{"layers" => nil}, _), do: "Not enough free memory for this"

  defp card_note(%{"integrated" => true}, _),
    do: "Built-in graphics, usually no faster than the processor"

  defp card_note(%{"layers" => all}, all), do: "Does all the work"
  defp card_note(_, _), do: "Does most of the work, and the processor helps"

  defp gigabytes(mib), do: "#{:erlang.float_to_binary(mib / 1024, decimals: 1)} GB"

  attr :name, :string, required: true
  attr :value, :string, required: true
  attr :chosen, :string, required: true
  attr :title, :string, required: true
  attr :disabled, :boolean, default: false
  slot :inner_block, required: true

  defp choice(assigns) do
    ~H"""
    <label class={[
      "flex gap-4 rounded-2xl border px-5 py-4 transition-colors",
      @chosen == @value && "border-kitty bg-kitty-soft",
      @chosen != @value && "border-line bg-white",
      if(@disabled, do: "opacity-50", else: "cursor-pointer hover:border-kitty")
    ]}>
      <input
        type="radio"
        name={@name}
        value={@value}
        checked={@chosen == @value}
        disabled={@disabled}
        class="mt-1 accent-ink"
      />
      <span>
        <span class="block text-sm font-semibold">{@title}</span>
        <span class="mt-0.5 block text-sm text-ink-soft">{render_slot(@inner_block)}</span>
      </span>
    </label>
    """
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <div class="min-h-screen bg-paper font-serif text-ink selection:bg-kitty">
      <Layouts.site_header active={:settings} flash={@flash} />

      <div class="mx-auto max-w-3xl px-6 py-14 font-sans md:px-8">
        <h1 class="font-serif text-5xl font-black tracking-tight">Settings</h1>
        <p class="mt-3 text-base text-ink-soft">
          Fineshyt's AI runs on this computer. Describing photos is the heaviest part.
        </p>

        <section class="mt-10 rounded-3xl bg-kitty-soft p-6">
          <p class="text-sm">Photos are described on</p>
          <p id="device" class="mt-1 text-lg font-bold">
            <%= cond do %>
              <% @hardware["device"] == "CPU" -> %>
                The processor (CPU)
              <% @hardware["device"] -> %>
                {@hardware["device"]}
              <% @hardware -> %>
                Your Mac's graphics
              <% true -> %>
                The AI service you started yourself
            <% end %>
          </p>
          <p :if={@hardware["gave_up_on_card"]} class="mt-2 text-sm text-[#a3324f]">
            The AI kept stopping on your graphics card, so it moved to the processor. Closing other
            apps that use the card, then saving again below, may help.
          </p>
          <p :if={@hardware["error"]} class="mt-2 text-sm text-[#a3324f]">
            Fineshyt couldn't check for graphics cards: {@hardware["error"]}. Updating your graphics
            driver may help.
          </p>

          <div class="mt-5 flex flex-wrap items-center gap-4">
            <button
              type="button"
              phx-click="test"
              disabled={@test == :running}
              class="rounded-full bg-kitty px-6 py-3 text-sm font-semibold transition hover:brightness-95 disabled:opacity-50"
            >
              {if @test == :running, do: "Testing…", else: "Test it"}
            </button>
            <p id="test-result" role="status" class="text-sm">
              <%= case @test do %>
                <% nil -> %>
                  Describes a sample picture and times it.
                <% :running -> %>
                  This can take a minute or two, longer during an import.
                <% :starting -> %>
                  The AI is still starting. Try again in a minute.
                <% :failed -> %>
                  That didn't work.
                  <.link navigate={~p"/report"} class="underline">Report a problem</.link>
                <% {:works, seconds, subject} -> %>
                  <b>It works.</b>
                  One picture took {seconds} {if seconds == 1, do: "second", else: "seconds"}. It saw: “{subject}”
              <% end %>
            </p>
          </div>
        </section>

        <form
          :if={@hardware["choosable"]}
          id="settings-form"
          phx-change="choose"
          phx-submit="save"
          class="mt-12"
        >
          <fieldset>
            <legend class="font-serif text-2xl font-bold">Describe photos on</legend>
            <div class="mt-4 space-y-3">
              <.choice name="run_on" value="auto" chosen={@chosen["run_on"]} title="Automatic">
                Uses your graphics card if it can help. Best for most people.
              </.choice>
              <.choice
                :for={card <- @hardware["cards"]}
                name="run_on"
                value={card["name"]}
                chosen={@chosen["run_on"]}
                title={card["name"]}
                disabled={card["layers"] == nil}
              >
                {card_note(card, @hardware["all_layers"])}. {gigabytes(card["free"])} of {gigabytes(
                  card["total"]
                )} was free when the AI last started.
              </.choice>
              <.choice name="run_on" value="cpu" chosen={@chosen["run_on"]} title="Processor only">
                Much slower. Choose this to keep the graphics card free for something else.
              </.choice>
            </div>
          </fieldset>

          <fieldset class="mt-10">
            <legend class="font-serif text-2xl font-bold">How hard your processor works</legend>
            <div class="mt-4 space-y-3">
              <.choice name="effort" value="light" chosen={@chosen["effort"]} title="Light">
                Slowest. For using the computer for other things during an import.
              </.choice>
              <.choice name="effort" value="balanced" chosen={@chosen["effort"]} title="Balanced">
                Leaves some room, and lets your other apps go first.
              </.choice>
              <.choice name="effort" value="full" chosen={@chosen["effort"]} title="Full speed">
                For when you're leaving it to run. Other apps may feel slow.
              </.choice>
            </div>
          </fieldset>

          <div class="mt-8 flex items-center gap-4">
            <button
              type="submit"
              disabled={@chosen == @saved and !@hardware["gave_up_on_card"]}
              class="rounded-full bg-kitty px-8 py-3 text-base font-bold transition-colors hover:bg-[#ff9fb6] disabled:cursor-not-allowed disabled:opacity-40"
            >
              Save
            </button>
            <p class="text-sm text-ink-soft">
              Saving restarts the AI. An import carries on by itself afterwards.
            </p>
          </div>
        </form>

        <p :if={@hardware && !@hardware["choosable"]} class="mt-8 text-sm text-ink-soft">
          Macs share memory between graphics and processor, so there's nothing to set up here.
        </p>
      </div>
    </div>
    """
  end
end
