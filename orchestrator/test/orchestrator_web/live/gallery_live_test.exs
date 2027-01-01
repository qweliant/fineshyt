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

    html = view |> form("#narrow", kind: "street", stars: "4") |> render_change()
    assert html =~ "/uploads/a.jpg"
    refute html =~ "/uploads/b.jpg"
    refute html =~ "/uploads/c.jpg"

    assert html =~ "Showing <b class=\"text-ink\">1</b> of 3 photos"
    html = view |> element("#narrowed button", "Street") |> render_click()
    assert html =~ "Showing <b class=\"text-ink\">2</b> of 3 photos"

    html = view |> element("#narrowed button", "Show all photos") |> render_click()
    assert html =~ "/uploads/b.jpg"
    assert html =~ "All 3 photos"
    refute has_element?(view, "#narrowed")
  end

  test "an empty result isn't an empty library, and rejected photos are elsewhere",
       %{conn: conn} do
    {:ok, _, html} = live(conn, "/gallery")
    assert html =~ "No photos yet."

    a = photo("a", %{project: "Film", preference_score: 90})
    photo("b", %{preference_score: 10})
    photo("c", %{preference_score: 20, manual_match: true})
    for name <- ["gone", "gone2"], do: photo(name, %{curation_status: "rejected"})
    {:ok, view, _} = live(conn, "/gallery")

    html = view |> form("#search", q: "nothing like it") |> render_change()
    assert html =~ "No photos match all of that."
    refute html =~ "No photos yet."
    view |> element("#narrowed button", "Show all photos") |> render_click()

    # The badge and the filter agree, picks included.
    html = view |> form("#narrow", taste: "match") |> render_change()
    assert html =~ "Showing <b class=\"text-ink\">2</b> of 3 photos"
    assert html |> String.split("Suits your taste") |> length() == 3
    view |> form("#narrow", taste: "", project: "-") |> render_change()
    refute has_element?(view, "#photo-#{a.id}")

    # Going there starts afresh, and deleting says how many it really deletes.
    html = view |> element("button", "Rejected") |> render_click()
    assert html =~ "All 2 photos"
    html = view |> form("#search", q: "gone2") |> render_change()
    assert html =~ "Showing <b class=\"text-ink\">1</b> of 2 photos"
    assert html =~ "Delete all 2 for good"
    html = view |> element("button", "Gallery") |> render_click()
    assert html =~ "All 3 photos"
    assert has_element?(view, "#photo-#{a.id}")
  end

  @tag :tmp_dir
  test "export takes what's showing, not the whole project", %{conn: conn, tmp_dir: dir} do
    for {name, stars} <- [{"a", 5}, {"b", 4}, {"c", 1}] do
      path = Path.join(dir, name <> ".jpg")
      File.write!(path, name)
      photo(name, %{file_path: path, project: "Film", user_rating: stars})
    end

    {:ok, view, _} = live(conn, "/gallery?project=Film")
    view |> form("#narrow", stars: "5") |> render_change()
    view |> element("button", "Export this one") |> render_click()
    choices = %{"files" => "jpegs", "stars" => "four"}
    view |> form("#export-form", %{"export" => choices}) |> render_change()
    assert render_async(view, 2_000) =~ "All 1 photo can be exported."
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

  test "rate, clear, pick and reject from the thumbnail, without it moving", %{conn: conn} do
    [a, b] = [photo("a", %{subject: "A cat", project: "Pets"}), photo("b")]
    {:ok, view, html} = live(conn, "/gallery")
    assert html =~ "A cat"
    assert view |> element("#photo-#{a.id}") |> render() =~ "Pets"
    order = fn -> Regex.scan(~r/id="photo-(\d+)"/, render(view), capture: :all_but_first) end
    before = order.()

    view |> element("#photo-#{a.id} button[aria-label='Rate 4']") |> render_click()
    assert Photos.get_photo!(a.id).user_rating == 4
    view |> element("#photo-#{a.id} button[aria-label='Clear rating']") |> render_click()
    assert Photos.get_photo!(a.id).user_rating == nil
    view |> element("#photo-#{a.id} button[aria-label=Pick]") |> render_click()
    assert Photos.get_photo!(a.id).manual_match
    assert order.() == before

    view |> element("#photo-#{b.id}") |> render_keydown(%{"key" => "x"})
    refute has_element?(view, "#photo-#{b.id}")
    assert has_element?(view, "#photo-#{a.id}")
    assert Photos.get_photo!(b.id).curation_status == "rejected"
  end

  test "the viewer has the details, tags and project, and typing isn't a shortcut", %{conn: conn} do
    a = photo("a", %{subject: "A cat", lighting_critique: "Soft", suggested_tags: ["pet"]})
    photo("b")
    {:ok, view, _} = live(conn, "/gallery")
    view |> element("#photo-#{a.id} button[phx-click=open_photo]") |> render_click()
    assert view |> element("#photo-details") |> render() =~ "Soft"

    render_keydown(element(view, "#photo-viewer"), %{"key" => "x", "typing" => true})
    view |> form("#photo-details form", %{"tag" => "fluffy"}) |> render_submit()
    assert has_element?(view, "#photo-details span", "fluffy")
    view |> element("#photo-details button[phx-value-tag=pet]") |> render_click()
    photo = Photos.get_photo!(a.id)
    assert {photo.suggested_tags, photo.curation_status} == {["fluffy"], "pending"}

    view |> element("#photo-details button[phx-click=collect]") |> render_click()

    view |> element("#photo-details button[phx-click=collect]") |> render_click()
    view |> form("#collect-form", project: "new") |> render_change()
    view |> form("#collect-form", new_project: " Garden ") |> render_submit()
    assert Photos.get_photo!(a.id).project == "Garden"
    assert view |> element("#photo-details") |> render() =~ "Garden"

    view |> element("#photo-details button", "Delete from Fineshyt") |> render_click()
    refute has_element?(view, "#photo-#{a.id}")
    assert view |> element("#photo-viewer img") |> render() =~ "/uploads/b.jpg"
  end
end
