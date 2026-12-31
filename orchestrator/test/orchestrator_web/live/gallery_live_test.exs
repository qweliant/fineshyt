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

  test "search matches words anywhere, in any order", %{conn: _conn} do
    photo("DSC7523", %{
      subject: "A flower in the rain",
      suggested_tags: ["close-up", "moody"],
      content_type: "still_life",
      project: "Garden"
    })

    photo("other", %{subject: "A quiet location"})
    count = &Photos.count_photos(search: &1)

    for q <- ["rain flowers", "close-up", "MOODY garden", "still life", "7523", "dsc"],
        do: assert({q, count.(q)} == {q, 1})

    for q <- ["cat", "flower quiet", "uploading", "%"],
        do: assert({q, count.(q)} == {q, if(q == "%", do: 2, else: 0)})
  end

  test "kind and stars combine, and clear together", %{conn: conn} do
    photo("a", %{content_type: "street", user_rating: 4})
    photo("b", %{content_type: "street", user_rating: 2})
    photo("c", %{content_type: "portrait", user_rating: 5})
    {:ok, view, _} = live(conn, "/gallery")

    html = view |> form("form[phx-change=narrow]", kind: "street", stars: "4") |> render_change()
    assert html =~ "/uploads/a.jpg"
    refute html =~ "/uploads/b.jpg"
    refute html =~ "/uploads/c.jpg"

    html = view |> element("button", "Clear filters") |> render_click()
    assert html =~ "/uploads/b.jpg"
    refute html =~ "Clear filters"
  end

  test "a project link opens the gallery on that project", %{conn: conn} do
    photo("a", %{project: "Film"})
    photo("b")
    {:ok, _view, html} = live(conn, "/gallery?project=Film")
    assert html =~ "/uploads/a.jpg"
    refute html =~ "/uploads/b.jpg"
  end

  test "the viewer opens, moves, rates and rejects", %{conn: conn} do
    [a, b] = [photo("a"), photo("b")]
    {:ok, view, _} = live(conn, "/gallery")
    key = &render_keydown(element(view, "#photo-viewer"), &1)
    showing = fn -> view |> element("#photo-viewer img") |> render() end

    view |> element("#photo-#{a.id} button[phx-click=open_photo]") |> render_click()
    assert showing.() =~ "/uploads/a.jpg"

    key.(%{"key" => "5", "mod" => true})
    assert Photos.get_photo!(a.id).user_rating == nil

    key.(%{"key" => "4"})
    assert Photos.get_photo!(a.id).user_rating == 4
    assert showing.() =~ "/uploads/a.jpg"

    # Rejecting shows the photo that is left, then closes when none are.
    key.(%{"key" => "x"})
    assert Photos.get_photo!(a.id).curation_status == "rejected"
    assert showing.() =~ "/uploads/b.jpg"

    key.(%{"key" => "Escape"})
    refute has_element?(view, "#photo-viewer")
    assert Photos.get_photo!(b.id).curation_status == "pending"
  end

  test "a new project is suggested on other photos right away", %{conn: conn} do
    [a, _b] = [photo("a"), photo("b")]
    {:ok, view, _} = live(conn, "/gallery")
    view |> form("#photo-#{a.id} form", project: "Garden") |> render_submit()

    assert has_element?(view, "#project-names option[value=Garden]")
    assert has_element?(view, "input[name=project][list=project-names]")
  end
end
