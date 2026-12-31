defmodule OrchestratorWeb.CuratorLiveTest do
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  test "import page renders with usable quick-access paths", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/")

    for suggestion <- Orchestrator.FolderPicker.suggestions(), do: assert(html =~ suggestion)
    refute html =~ "~/Desktop"
  end

  test "an import moves from scanning to progress to done", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")
    html = view |> element("form") |> render_submit(%{"dir_path" => "/photos", "sample" => "5"})
    assert html =~ "Looking through your folder"

    Orchestrator.Repo.delete_all(Oban.Job)
    job = insert_conversion()
    send(view.pid, {:import_started, 1, 7})
    assert render(view) =~ "0 photos ready to rate"

    # A reload picks the import back up.
    file = Path.join(System.tmp_dir!(), "vision-device-#{System.unique_integer([:positive])}")
    File.write!(file, ~s({"device": "NVIDIA GeForce RTX 4060"}))
    System.put_env("FINESHYT_HARDWARE_FILE", file)

    on_exit(fn ->
      System.delete_env("FINESHYT_HARDWARE_FILE")
      File.rm(file)
    end)

    {:ok, _, html} = live(conn, "/")
    assert html =~ "Describing on: NVIDIA GeForce RTX 4060."
    assert html =~ "Getting photos ready"

    Orchestrator.Repo.delete!(job)
    send(view.pid, {:conversion_failed, "ref", "a.nef", "corrupt"})
    html = render(view)
    assert html =~ "All done."
    assert html =~ "7 more new photos"
    assert html =~ "1 couldn&#39;t be opened."
  end

  test "an import with nothing new finishes", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")
    send(view.pid, {:import_started, 0, 0})
    assert render(view) =~ "Nothing new to import"
  end

  test "stopping leaves waiting photos retryable", %{conn: conn} do
    {:ok, photo} =
      Orchestrator.Photos.create_photo(%{file_path: "/x/a.jpg", curation_status: "pending"})

    {:ok, view, _} = live(conn, "/")
    send(view.pid, :stop_sweep)
    render(view)
    assert Orchestrator.Photos.get_photo!(photo.id).curation_status == "failed"
  end

  defp insert_conversion do
    %{"file_path" => "/photos/a.nef"}
    |> Orchestrator.Workers.ConversionWorker.new()
    |> Oban.insert!()
  end
end
