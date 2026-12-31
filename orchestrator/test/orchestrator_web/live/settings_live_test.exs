defmodule OrchestratorWeb.SettingsLiveTest do
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Orchestrator.{FakeAiWorker, Hardware}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    files = %{
      "FINESHYT_HARDWARE_FILE" => Path.join(dir, "hardware.json"),
      "FINESHYT_SETTINGS_FILE" => Path.join(dir, "settings.json")
    }

    System.put_env(files)
    on_exit(fn -> Enum.each(files, fn {name, _} -> System.delete_env(name) end) end)
    %{hardware: files["FINESHYT_HARDWARE_FILE"], settings: files["FINESHYT_SETTINGS_FILE"]}
  end

  defp card(name, layers),
    do: %{name: name, free: 3367, total: 3962, integrated: false, layers: layers}

  defp report(file, extra \\ %{}) do
    base = %{
      device: "RTX 3050 Ti and CPU",
      choosable: true,
      cards: [card("RTX 3050 Ti", 6), card("Tiny", nil)],
      all_layers: 29,
      error: nil,
      gave_up_on_card: false
    }

    File.write!(file, Jason.encode!(Map.merge(base, extra)))
  end

  test "shows the hardware and saves a choice for the shell", %{conn: conn} = ctx do
    report(ctx.hardware)
    {:ok, view, html} = live(conn, "/settings")
    assert html =~ "RTX 3050 Ti and CPU"
    assert html =~ "3.3 GB of 3.9 GB"
    assert has_element?(view, "input[value=auto][checked]")
    assert has_element?(view, "input[value=Tiny][disabled]")

    form = form(view, "#settings-form")
    render_change(form, %{"run_on" => "RTX 3050 Ti", "effort" => "light"})
    assert render_submit(form) =~ "Saved."

    saved = Jason.decode!(File.read!(ctx.settings))
    assert %{"run_on" => "RTX 3050 Ti", "effort" => "light", "saved_at" => _} = saved
    if dir = System.get_env("SHOT_DIR"), do: File.write!(Path.join(dir, "page.html"), html)

    {:ok, view, _} = live(conn, "/settings")
    assert has_element?(view, ~s(input[value="RTX 3050 Ti"][checked]))

    # The shell reports back when the model has moved.
    report(ctx.hardware, %{device: "CPU", gave_up_on_card: true})
    send(view.pid, :refresh)
    assert render(view) =~ "kept stopping on your graphics card"
  end

  test "refuses choices that don't exist, and survives a broken file", ctx do
    report(ctx.hardware)
    assert {:error, _} = Hardware.save(%{"run_on" => "Nope", "effort" => "light"})
    assert {:error, _} = Hardware.save(%{"run_on" => "cpu", "effort" => "max"})
    File.write!(ctx.settings, "{oops")
    assert Hardware.settings() == %{"run_on" => "auto", "effort" => "balanced"}
  end

  test "tests the AI with a sample picture", %{conn: conn} do
    test = self()

    FakeAiWorker.start(%{
      "/api/v1/curate" => fn %{"file" => file} ->
        send(test, {:sent, File.read!(file.path)})
        {200, %{"subject" => "A sunny hill"}}
      end
    })

    {:ok, view, html} = live(conn, "/settings")
    # Without the desktop app there's nothing to choose.
    refute html =~ "Processor only"
    view |> element("button", "Test it") |> render_click()
    html = render_async(view)
    assert html =~ "It works."
    assert html =~ "A sunny hill"
    assert_received {:sent, <<0xFF, 0xD8, _::binary>>}
  end

  test "says when the AI is still starting", %{conn: conn} do
    FakeAiWorker.start(%{"/api/v1/curate" => {503, %{"detail" => "loading"}}})
    {:ok, view, _} = live(conn, "/settings")
    view |> element("button", "Test it") |> render_click()
    assert render_async(view) =~ "still starting"
  end
end
