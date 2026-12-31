defmodule OrchestratorWeb.GalleryLiveTest do
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Orchestrator.Photos

  defp photo(name, attrs \\ %{}) do
    {:ok, photo} =
      Photos.create_photo(
        Map.merge(
          %{file_path: "/x/#{name}.jpg", url: "/uploads/#{name}.jpg", curation_status: "pending"},
          attrs
        )
      )

    photo
  end

  test "new photos wait for a click, and descriptions fill in", %{conn: conn} do
    first = photo("first")
    {:ok, view, html} = live(conn, "/gallery")
    assert html =~ "describing…"

    second = photo("second")
    send(view.pid, {:photo_ready, second.id})
    html = render(view)
    assert html =~ "Show 1 new photo"
    refute html =~ "/uploads/second.jpg"

    html = view |> element("button", "Show 1 new photo") |> render_click()
    assert html =~ "/uploads/second.jpg"

    Photos.describe_photo(first.id, %{"subject" => "A cat"})
    send(view.pid, {:curation_complete, "ref", %{}, "first.jpg"})
    assert render(view) =~ "A cat"
  end

  test "an undescribed photo can be rated and retried in place", %{conn: conn} do
    photo = photo("a", %{curation_status: "failed", failure_reason: "timed out"})
    {:ok, view, html} = live(conn, "/gallery")
    assert html =~ "No description"

    view |> element("button[phx-click=rate][phx-value-rating='5']") |> render_click()
    view |> element("button[phx-click=retry_photo]") |> render_click()
    assert %{user_rating: 5, curation_status: "pending"} = Photos.get_photo!(photo.id)
  end

  test "messages are shown to the user", %{conn: conn} do
    photo("a", %{curation_status: "failed"})
    {:ok, view, _} = live(conn, "/gallery")
    assert view |> element("button[phx-click=retry_photo]") |> render_click() =~ "Trying again."
  end

  test "a project page leads back to all projects", %{conn: conn} do
    photo("a", %{project: "Film"})
    {:ok, view, _} = live(conn, "/projects?p=Film")
    html = view |> element("a", "All projects") |> render_click()
    assert html =~ "1 project"
  end
end
