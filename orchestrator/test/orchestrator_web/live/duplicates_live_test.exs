defmodule OrchestratorWeb.DuplicatesLiveTest do
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Orchestrator.{FakeAiWorker, Photos}
  alias Orchestrator.Photos.Photo
  alias Orchestrator.Workers.{BurstDetectionWorker, DupDetectionWorker}
  alias OrchestratorWeb.DuplicatesLive

  # Undo restores only photos whose file is still there.
  setup do
    dir = Path.join(System.tmp_dir!(), "duplicates-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  defp photo(dir, name, attrs) do
    path = Path.join(dir, name <> ".jpg")
    File.write!(path, "")
    base = %{file_path: path, url: URI.encode("/uploads/#{name}.jpg")}
    {:ok, photo} = Photos.create_photo(Map.merge(base, attrs))
    photo
  end

  # Group `g`, with photos g1 (the sharpest), g2, …
  defp burst(dir, g, n) do
    for i <- 1..n,
        do: photo(dir, "b#{g}-#{i}", %{burst_group: g, sharpness_score: 100 - 10 * i})
  end

  defp copies(dir, g, names), do: for(name <- names, do: photo(dir, name, %{dup_group: g}))

  defp rejected?(photo), do: Photos.get_photo!(photo.id).curation_status == "rejected"
  defp click(view, selector, text), do: view |> element(selector, text) |> render_click()

  defp toggle(view, photo),
    do: click(view, "button[phx-click=toggle][phx-value-id='#{photo.id}']")

  defp click(view, selector), do: view |> element(selector) |> render_click()

  describe "bursts" do
    test "keep the suggested photo, and undo it", %{conn: conn, dir: dir} do
      [a, b, c] = burst(dir, 1, 3)
      {:ok, view, html} = live(conn, "/duplicates?show=bursts")
      assert html =~ "1 group to go."
      assert html =~ "It&#39;s the sharpest of the 3."
      assert html =~ "The other 2 go to Rejected, where you can restore them."

      html = click(view, "#group-1 button", "Keep 1, reject 2")
      assert html =~ "Kept 1, rejected 2."
      refute has_element?(view, "#group-1")
      assert Enum.map([a, b, c], &rejected?/1) == [false, true, true]
      assert Photos.get_photo!(a.id).burst_group == nil

      click(view, "#undo button", "Undo")
      assert has_element?(view, "#group-1 button", "Keep 1, reject 2")
      refute has_element?(view, "#undo")
      refute Enum.any?([a, b, c], &rejected?/1)
    end

    test "choose which to keep, and the choice survives undo", %{conn: conn, dir: dir} do
      [a, b, c] = burst(dir, 1, 3)
      {:ok, view, _} = live(conn, "/duplicates")

      toggle(view, c)
      assert has_element?(view, "#group-1 button", "Keep 2, reject 1")
      toggle(view, a)
      assert has_element?(view, "#group-1 button", "Keep 1, reject 2")
      toggle(view, c)
      assert has_element?(view, "#group-1 button", "Reject all 3")
      for p <- [a, b, c], do: toggle(view, p)
      assert has_element?(view, "#group-1 button", "Keep all 3")
      toggle(view, a)

      click(view, "#group-1 button", "Keep 2, reject 1")
      assert Enum.map([a, b, c], &rejected?/1) == [true, false, false]
      assert Photos.list_burst_groups() == []

      click(view, "#undo button", "Undo")
      assert has_element?(view, "#group-1 button", "Keep 2, reject 1")
    end

    test "not a burst, and undo", %{conn: conn, dir: dir} do
      photos = burst(dir, 1, 2)
      {:ok, view, _} = live(conn, "/duplicates")
      assert click(view, "#group-1 button", "These aren't a burst") =~ "None were rejected."
      refute Enum.any?(photos, &rejected?/1)
      assert Photos.list_burst_groups() == []

      click(view, "#undo button", "Undo")
      assert has_element?(view, "#group-1")
    end

    test "all at once follows the choices made, and undoes", %{conn: conn, dir: dir} do
      [a, b] = burst(dir, 1, 2)
      [c, d, e] = burst(dir, 2, 3)
      {:ok, view, _} = live(conn, "/duplicates")
      toggle(view, b)
      toggle(view, a)

      button = element(view, "button[phx-click=decide_all]", "Keep the best of all 2 groups")
      assert render(button) =~ "This keeps 2 photos and rejects 3"
      assert render_click(button) =~ "Kept 2, rejected 3."
      assert Enum.map([a, b, c, d, e], &rejected?/1) == [true, false, false, true, true]

      click(view, "#undo button", "Undo")
      assert has_element?(view, "#group-1")
      assert has_element?(view, "#group-2")
      refute Enum.any?([a, b, c, d, e], &rejected?/1)
    end

    test "undo says when photos are gone for good", %{conn: conn, dir: dir} do
      burst(dir, 1, 2)
      {:ok, view, _} = live(conn, "/duplicates")
      click(view, "#group-1 button", "Keep 1, reject 1")
      Photos.empty_trash()
      click(view, "#undo button", "Undo")
      assert render(view) =~ "1 photo couldn&#39;t be put back"
    end

    test "shows a page at a time, and undo returns to the group's page", ctx do
      for g <- 1..12, do: burst(ctx.dir, g, 2)
      {:ok, view, html} = live(ctx.conn, "/duplicates")
      assert html =~ "Page 1 of 2"
      refute has_element?(view, "#group-11")

      click(view, "nav a", "Next")
      refute has_element?(view, "#group-1")
      click(view, "#group-12 button", "Keep 1, reject 1")
      click(view, "nav a", "Previous")
      assert has_element?(view, "#group-1")
      click(view, "#undo button", "Undo")
      assert has_element?(view, "#group-12")

      # Deciding the whole last page steps back to the one before.
      for g <- 11..12, do: click(view, "#group-#{g} button", "Keep 1, reject 1")
      assert has_element?(view, "#group-1")
    end

    test "long bursts are shortened until asked", %{conn: conn, dir: dir} do
      last = dir |> burst(1, 9) |> List.last()
      {:ok, view, _} = live(conn, "/duplicates")
      refute has_element?(view, "#look-#{last.id}")
      click(view, "#group-1 button", "Show 3 more")
      assert has_element?(view, "#look-#{last.id}")
    end
  end

  test "compare closely with the keyboard", %{conn: conn, dir: dir} do
    [a, b, c] = burst(dir, 1, 3)
    {:ok, view, _} = live(conn, "/duplicates")
    key = &render_hook(view, "compare_key", %{"key" => &1})

    panes = fn ->
      view |> render() |> LazyHTML.from_document() |> LazyHTML.query("[data-pane] img")
    end

    showing = fn -> panes.() |> LazyHTML.attribute("src") end
    url = & &1.url

    click(view, "#look-#{b.id}")
    assert showing.() == [url.(b)]
    key.("s")
    assert showing.() == [url.(b), url.(a)]
    key.(" ")
    assert showing.() == [url.(a), url.(b)]
    render_hook(view, "compare_with", %{"id" => "#{c.id}"})
    assert showing.() == [url.(a), url.(c)]
    key.("ArrowLeft")
    assert showing.() == [url.(c), url.(a)]
    assert view |> element("#compare button", "4×") |> render_click() =~ ~s(data-zoom="4")

    key.("k")
    assert has_element?(view, "#compare button", "Keep 2, reject 1")

    # Rejecting the only photo chosen leaves a suggestion, not "reject all".
    key.("k")
    key.("ArrowRight")
    key.("x")
    assert rejected?(a)
    assert showing.() == [url.(b), url.(c)]
    assert has_element?(view, "#compare button", "Keep 1, reject 1")
    click(view, "#compare-undo button", "Undo")
    refute rejected?(a)

    key.("x")
    key.("x")
    refute has_element?(view, "#compare")
    key.("x")
    assert length(Enum.filter([a, b, c], &rejected?/1)) == 2

    {:ok, view, _} = live(conn, "/duplicates")
    refute has_element?(view, "#group-1")
  end

  test "copies suggest the original", %{conn: conn, dir: dir} do
    [copy, original] = copies(dir, 1, ["Beach copy", "Beach"])
    {:ok, view, html} = live(conn, "/duplicates?show=copies")
    assert html =~ "most likely the original"
    click(view, "#group-1 button", "Keep 1, reject 1")
    assert rejected?(copy)
    refute rejected?(original)

    # Undoing from the other view goes back to it.
    click(view, "nav a", "Bursts")
    click(view, "#undo button", "Undo")
    assert_patch(view, "/duplicates?show=copies")
    refute rejected?(copy)

    assert click(view, "#group-1 button", "These aren't copies") =~ "None were rejected."
    click(view, "#undo button", "Undo")
    copies(dir, 2, ["Lake", "Lake (1)", "Lake (2)"])
    {:ok, view, _} = live(conn, "/duplicates?show=copies")
    assert view |> element("button[phx-click=decide_all]") |> render_click() =~ "rejected 3."
    click(view, "#undo button", "Undo")
    assert length(Photos.list_dup_groups()) == 2
  end

  describe "looking" do
    test "bursts: never, running, found", %{conn: conn, dir: dir} do
      [a, b] =
        for i <- 1..2, do: photo(dir, "x#{i}", %{clip_embedding: List.duplicate(0.1, 768)})

      {:ok, view, html} = live(conn, "/duplicates")
      assert html =~ "Not looked for bursts yet."
      assert click(view, "#nothing button", "Find bursts") =~ "Looking for bursts…"
      refute has_element?(view, "#nothing button")

      # Still so after coming back.
      {:ok, view, html} = live(conn, "/duplicates")
      assert html =~ "Looking for bursts…"

      groups = [%{group_id: 1, photo_ids: [a.id, b.id]}]
      FakeAiWorker.start(%{"/api/v1/detect_bursts" => {200, %{groups: groups}}})
      assert :ok = perform(BurstDetectionWorker)
      assert render(view) =~ "Found 1 group."
      assert has_element?(view, "#group-1")
    end

    test "copies: nothing found, and a new search ends undo", %{conn: conn, dir: dir} do
      copies(dir, 1, ["Beach", "Beach copy"])
      {:ok, view, _} = live(conn, "/duplicates?show=copies")
      click(view, "#group-1 button", "Keep 1, reject 1")
      assert has_element?(view, "#undo")
      click(view, "#nothing button", "Find copies")
      perform(DupDetectionWorker)
      assert render(view) =~ "Nothing to choose between."
      refute has_element?(view, "#undo")
    end

    test "a search that ends without a word, or fails", %{conn: conn} do
      {:ok, view, _} = live(conn, "/duplicates")
      click(view, "#nothing button", "Find bursts")
      Oban.drain_queue(queue: :preference)
      send(view.pid, :check_search)
      assert render(view) =~ "Nothing to choose between."

      click(view, "#nothing button", "Look again")
      Orchestrator.Repo.update_all(Oban.Job, set: [state: "discarded"])
      send(view.pid, :check_search)
      assert render(view) =~ "That didn&#39;t work."
      assert has_element?(view, "#nothing button", "Try again")
    end
  end

  test "the gallery's tabs lead here", %{conn: conn} do
    {:ok, view, _} = live(conn, "/gallery")
    assert has_element?(view, "a[href='/duplicates?show=bursts']", "Bursts")
    assert has_element?(view, "a[href='/duplicates?show=copies']", "Copies")
  end

  defp perform(worker), do: worker.perform(%Oban.Job{args: %{}, attempt: 1, max_attempts: 1})

  defp scored(sharp, exposure \\ nil, taste \\ nil) do
    %Photo{
      id: System.unique_integer([:positive]),
      file_path: "/x.jpg",
      sharpness_score: sharp,
      exposure_score: exposure,
      preference_score: taste
    }
  end

  test "why a burst photo is suggested" do
    reason = &DuplicatesLive.reason(:bursts, &1)
    assert reason.([scored(95), scored(50)]) == "Clearly the sharper of the two."
    assert reason.([scored(60), scored(50), scored(40)]) == "It's the sharpest of the 3."
    assert reason.([scored(14), scored(10)]) =~ "Only a little sharper"
    assert reason.([scored(80, 88), scored(80, 71)]) =~ "better exposed"
    assert reason.([scored(80, 88, 69), scored(80, 88, 60)]) =~ "closer to your taste"
    assert reason.([scored(80, 88, 60), scored(80, 88, 60)]) =~ "It's a tie"
    assert reason.([scored(80), scored(nil)]) =~ "Not every photo has been measured"
  end

  test "why a copy is suggested" do
    named = &%Photo{file_path: "/a/#{&1}.jpg", user_rating: &2}
    reason = &DuplicatesLive.reason(:copies, &1)
    assert reason.([named.("Beach", nil), named.("Beach copy", 5)]) =~ "the original"
    assert reason.([named.("Beach (1)", 4), named.("Beach copy", nil)]) =~ "most stars"
    assert reason.([named.("Beach (1)", nil), named.("Beach copy", nil)]) =~ "added last"
  end

  test "what each photo is best at" do
    [a, b, c] = [scored(80, 60, 50), scored(70, 90, 50), scored(60, 50, 50)]

    assert DuplicatesLive.strengths([a, b, c]) == %{
             a.id => ["Sharpest"],
             b.id => ["Best exposed"]
           }

    assert DuplicatesLive.strengths([scored(nil), scored(nil)]) == %{}
  end
end
