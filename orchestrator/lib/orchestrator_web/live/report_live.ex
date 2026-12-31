defmodule OrchestratorWeb.ReportLive do
  @moduledoc """
  "Report a problem" at `/report`: shows the whole report, then helps the
  person send it themselves. See `Orchestrator.ProblemReport`.
  """

  use OrchestratorWeb, :live_view

  alias Orchestrator.ProblemReport

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Report a problem",
       report: ProblemReport.build(),
       email: ProblemReport.email(),
       couldnt_open: nil
     )}
  end

  @impl Phoenix.LiveView
  def handle_event("open", %{"target" => target}, socket) when target in ~w(email github) do
    {:noreply,
     socket
     |> assign(:couldnt_open, nil)
     |> start_async(:open, fn -> {target, ProblemReport.open(target)} end)}
  end

  @impl Phoenix.LiveView
  def handle_async(:open, {:ok, {_target, :ok}}, socket), do: {:noreply, socket}

  def handle_async(:open, {:ok, {target, :error}}, socket),
    do: {:noreply, assign(socket, :couldnt_open, target)}

  def handle_async(:open, {:exit, _}, socket),
    do: {:noreply, assign(socket, :couldnt_open, "email")}

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <div class="min-h-screen bg-paper font-serif text-ink selection:bg-kitty">
      <Layouts.site_header active={:report} flash={@flash} />

      <div id="report" phx-hook=".Report" class="mx-auto max-w-3xl px-6 py-14 font-sans md:px-8">
        <h1 class="font-serif text-5xl font-black tracking-tight">Report a problem</h1>
        <p class="mt-3 text-base text-ink-soft">
          Sorry about that! Nothing leaves your computer until you send it yourself.
          Your photos are never included.
        </p>

        <label for="what-happened" class="mt-10 mb-2 block text-sm font-semibold">
          What happened? <span class="font-normal text-ink-soft">(optional)</span>
        </label>
        <div id="what-happened-box" phx-update="ignore">
          <textarea
            id="what-happened"
            rows="3"
            autocomplete="off"
            placeholder="I was importing photos and it stopped halfway"
            class="w-full rounded-2xl border border-line bg-white px-5 py-4 text-sm placeholder-ink-soft/70 focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
          ></textarea>
        </div>

        <div class="mt-6 flex flex-wrap gap-3 text-sm">
          <button
            type="button"
            data-send="email"
            class="rounded-full bg-kitty px-6 py-3 font-semibold text-ink transition hover:brightness-95"
          >
            Copy and email it
          </button>
          <button
            type="button"
            data-send="copy"
            class="rounded-full border border-line bg-white px-6 py-3 transition-colors hover:bg-kitty-soft"
          >
            Just copy it
          </button>
          <button
            type="button"
            data-send="github"
            class="rounded-full px-4 py-3 text-ink-soft transition-colors hover:text-ink"
          >
            Copy and open GitHub (for developers, public)
          </button>
        </div>

        <p id="report-status" phx-update="ignore" role="status" class="mt-4 min-h-5 text-sm"></p>
        <p :if={@couldnt_open == "email"} role="alert" class="text-sm">
          Your email program didn't open. Start a new email yourself, to the address below.
        </p>
        <p :if={@couldnt_open == "github"} role="alert" class="text-sm">
          Your browser didn't open. Go to
          <span class="select-all">github.com/qweliant/fineshyt/issues</span>
          and paste the report there.
        </p>
        <p class="mt-2 text-sm text-ink-soft">
          Use email in your browser? Send it to <span class="select-all font-semibold text-ink">{@email}</span>.
        </p>

        <label for="report-text" class="mt-10 mb-1 block text-sm font-semibold">
          This is everything in the report
        </label>
        <p class="mb-3 text-sm text-ink-soft">
          Your name and the names of photos and folders are taken out. Have a quick look in case
          something slipped through.
        </p>
        <div id="report-text-box" phx-update="ignore">
          <textarea
            id="report-text"
            readonly
            rows="22"
            autocomplete="off"
            spellcheck="false"
            class="w-full rounded-2xl border border-line bg-white px-5 py-4 font-mono text-xs leading-relaxed focus:border-kitty focus:outline-none focus:ring-2 focus:ring-kitty-soft"
          >{@report}</textarea>
        </div>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".Report">
        const PASTE = "paste it in (Ctrl+V, or ⌘V on a Mac)"
        const NEXT = {
          copy: `You can now ${PASTE} wherever you like.`,
          email: `Your email will open in a moment: ${PASTE}, then send.`,
          github: `GitHub will open in your browser: ${PASTE}, then submit.`,
        }

        export default {
          mounted() {
            const story = this.el.querySelector("#what-happened")
            const report = this.el.querySelector("#report-text")
            const status = this.el.querySelector("#report-status")
            const details = report.value

            const update = () => {
              const text = story.value.trim()
              report.value = text ? `What happened:\n${text}\n\n${details}` : details
            }
            story.addEventListener("input", update)
            update()

            this.el.addEventListener("click", e => {
              const target = e.target.closest("[data-send]")?.dataset.send
              if (!target) return
              // Not navigator.clipboard, which the desktop window may refuse.
              // Copying a selection works everywhere, during a click.
              report.focus({preventScroll: true})
              report.select()
              const copied = document.execCommand("copy")
              status.textContent = copied
                ? `Copied! ${NEXT[target]}`
                : `Press Ctrl+C (⌘C on a Mac) to copy the report. ${NEXT[target]}`
              if (target !== "copy") this.pushEvent("open", {target})
            })
          }
        }
      </script>
    </div>
    """
  end
end
