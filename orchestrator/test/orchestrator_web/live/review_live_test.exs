defmodule OrchestratorWeb.ReviewLiveTest do
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Orchestrator.{Collections, Photos}

  # Restoring a rejected photo needs its file to be there.
  @file_path Path.expand("../../support/fixtures/gradient_800x600.jpg", __DIR__)

  # New photos are queued by preference score, so each comes after the last.
  defp photo(name, attrs \\ %{}) do
    {:ok, photo} =
      Photos.create_photo(
        Map.merge(
          %{
            file_path: @file_path,
            url: "/uploads/#{name}.jpg",
            subject: "Photo #{name}",
            preference_score: 100 - System.unique_integer([:positive, :monotonic])
          },
          attrs
        )
      )

    photo
  end

  defp review(conn, path \\ "/review") do
    {:ok, view, _html} = live(conn, path)
    view
  end

  defp key(view, key), do: view |> element("#review") |> render_hook("key", %{"key" => key})
  defp click(view, selector, text \\ nil), do: view |> element(selector, text) |> render_click()
  defp showing?(view, photo), do: has_element?(view, "#review-photo-#{photo.id}")
  defp rating(photo), do: Photos.get_photo!(photo.id).user_rating
  defp status(photo), do: Photos.get_photo!(photo.id).curation_status

  test "new photos are the ones without stars, with the next one loading ahead", %{conn: conn} do
    [a, b, rated] = [photo("a"), photo("b"), photo("rated", %{user_rating: 3})]
    view = review(conn)

    assert showing?(view, a)
    assert has_element?(view, "#review-next[src='#{b.url}']")
    assert render(view) =~ "1 of 2"

    for next <- ["ArrowRight", " "] do
      key(view, next)
      assert showing?(view, b)
      refute has_element?(view, "#review-next")
      key(view, "ArrowLeft")
      assert showing?(view, a)
    end

    key(view, "ArrowLeft")
    assert showing?(view, a)

    click(view, "button[phx-value-mode=rate][aria-pressed]")
    assert showing?(view, rated)
  end

  test "a second look starts with the lowest rating", %{conn: conn} do
    [high, low] = [photo("high", %{user_rating: 5}), photo("low", %{user_rating: 1})]
    view = review(conn, "/review?mode=rate")

    assert showing?(view, low)
    click(view, "button", "Next →")
    assert showing?(view, high)
    click(view, "button", "← Previous")
    assert showing?(view, low)
  end

  test "rating stays on the photo, by mouse or by key", %{conn: conn} do
    a = photo("a")
    photo("b")
    view = review(conn)

    click(view, "button[aria-label='4 stars']")
    assert rating(a) == 4
    assert showing?(view, a)
    assert has_element?(view, "button[aria-label='4 stars'][aria-pressed=true]")

    for {key, stars} <- [{"2", 2}, {"p", 5}, {"u", nil}, {"P", 5}, {"0", nil}] do
      key(view, key)
      assert {key, rating(a)} == {key, stars}
    end

    key(view, "3")
    click(view, "button[phx-click=unrate]")
    assert rating(a) == nil
    assert showing?(view, a)
  end

  test "rating moves on once that's switched on, but clearing doesn't", %{conn: conn} do
    [a, b] = [photo("a"), photo("b")]
    view = review(conn)
    assert has_element?(view, "button[role=switch][aria-checked=false]")
    click(view, "button[role=switch]")

    key(view, "4")
    assert rating(a) == 4
    assert showing?(view, b)
    key(view, "u")
    assert showing?(view, b)
  end

  test "undoing ratings goes back through them", %{conn: conn} do
    [a, b] = [photo("a"), photo("b")]
    view = review(conn)
    assert has_element?(view, "button[phx-click=undo][disabled]")

    key(view, "2")
    key(view, "4")
    # The same again isn't a change.
    key(view, "4")
    key(view, "ArrowRight")
    key(view, "5")

    key(view, "z")
    assert rating(b) == nil
    assert showing?(view, b)

    click(view, "button[phx-click=undo]")
    assert rating(a) == 2
    assert showing?(view, a)
    key(view, "Z")
    assert rating(a) == nil
    assert has_element?(view, "button[phx-click=undo][disabled]")
    key(view, "z")
  end

  test "a rejected photo comes back where it was", %{conn: conn} do
    [a, b, c] = [photo("a"), photo("b"), photo("c")]
    view = review(conn)
    key(view, "ArrowRight")

    key(view, "x")
    assert status(b) == "rejected"
    assert showing?(view, c)
    click(view, "button[phx-click=reject]")
    assert status(c) == "rejected"
    assert render(view) =~ "That was the last one"

    key(view, "ArrowLeft")
    assert showing?(view, a)

    key(view, "z")
    assert showing?(view, c)
    key(view, "z")
    assert status(b) == "complete"
    assert showing?(view, b)
    assert render(view) =~ "2 of 3"
    key(view, "ArrowRight")
    assert showing?(view, c)
  end

  test "undo returns to the mode it was done in", %{conn: conn} do
    [_a, b] = [photo("a"), photo("b")]
    photo("rated", %{user_rating: 1})
    view = review(conn)
    key(view, "ArrowRight")
    key(view, "x")

    click(view, "button[phx-value-mode=rate][aria-pressed]")
    key(view, "z")
    assert showing?(view, b)
    assert has_element?(view, "button[phx-value-mode=cull][aria-pressed=true]")
  end

  test "a reject that can't be undone says so", %{conn: conn} do
    a = photo("a", %{file_path: "/gone/a.jpg"})
    view = review(conn)
    key(view, "3")
    key(view, "x")
    assert key(view, "z") =~ "can&#39;t be brought back"
    key(view, "z")
    assert %{curation_status: "rejected", user_rating: 3} = Photos.get_photo!(a.id)
  end

  test "typing and open windows don't rate or reject", %{conn: conn} do
    a = photo("a")
    view = review(conn)

    # LiveView sends these keys even from a text field. The hook doesn't.
    refute has_element?(view, "[phx-window-keydown]")
    assert has_element?(view, "#review[phx-hook]")

    click(view, "button", "Add to collection")
    for key <- ~w(x 5 p z ?), do: key(view, key)
    assert %{curation_status: "complete", user_rating: nil} = Photos.get_photo!(a.id)
    refute has_element?(view, "#review-help")
    click(view, "#collect-dialog button", "Done")

    key(view, "?")
    assert has_element?(view, "#review-help")
    key(view, "x")
    assert status(a) == "complete"
    key(view, "Escape")
    refute has_element?(view, "#review-help")

    key(view, "x")
    assert status(a) == "rejected"
  end

  test "the photo goes in a collection, old or new", %{conn: conn} do
    a = photo("a")
    {:ok, prints} = Collections.create(%{name: "Prints"})
    view = review(conn)

    click(view, "button", "Add to collection")
    click(view, "#collect-dialog button", "Prints")
    assert MapSet.member?(MapSet.new(Collections.among(prints, [a.id])), a.id)
    click(view, "#collect-dialog button", "Done")
    refute has_element?(view, "#collect-dialog")

    click(view, "button", "Add to collection")
    view |> form("#collect-form", name: "Orange flowers") |> render_submit()
    refute has_element?(view, "#collect-dialog")
    assert render(view) =~ "Added to your new collection Orange flowers"
    assert showing?(view, a)
  end

  test "the photo goes in a project, and out again", %{conn: conn} do
    a = photo("a")
    photo("b", %{project: "Film"})
    view = review(conn)
    project = fn -> Photos.get_photo!(a.id).project end

    click(view, "button[phx-click=set_project]", "Film")
    assert project.() == "Film"
    click(view, "button[phx-click=clear_project]")
    assert project.() in [nil, ""]

    view |> form("#project-form", name: "  ") |> render_submit()
    assert project.() in [nil, ""]

    view |> form("#project-form", name: "Garden") |> render_change()
    assert has_element?(view, "#project-name[value=Garden]")
    view |> form("#project-form", name: " Garden ") |> render_submit()
    assert project.() == "Garden"
    refute has_element?(view, "#project-name[value=Garden]")
    assert has_element?(view, "button[phx-click=set_project][aria-pressed=true]", "Garden")
  end

  test "the panel shows what's known about the photo", %{conn: conn} do
    photo("a", %{
      subject: "A cat",
      artistic_mood: "Sleepy",
      lighting_critique: "Soft window light",
      suggested_tags: ["Indoors"],
      sharpness_score: 71
    })

    photo("b", %{subject: nil, curation_status: "pending"})
    view = review(conn)
    html = render(view)

    for text <- ["A cat", "Sleepy", "Soft window light", "indoors", "71"],
        do: assert(html =~ text)

    refute html =~ "Exposure"
    assert key(view, "ArrowRight") =~ "Describing…"
  end

  test "a photo deleted in the meantime is skipped", %{conn: conn} do
    [_a, b, c] = [photo("a"), photo("b"), photo("c")]
    view = review(conn)
    Orchestrator.Repo.delete!(b)
    key(view, "ArrowRight")
    assert showing?(view, c)
    assert render(view) =~ "2 of 2"
  end

  test "an empty library leads to importing", %{conn: conn} do
    view = review(conn)
    assert render(view) =~ "No photos to review yet"
    assert has_element?(view, "a[href='/']", "Import photos")
    # Nothing to do these to.
    for key <- ~w(1 u x z ArrowRight ArrowLeft), do: key(view, key)

    assert click(view, "button[phx-value-mode=rate][aria-pressed]") =~
             "Nothing to look at again yet"
  end

  test "the end of a queue leads on", %{conn: conn} do
    photo("a")
    view = review(conn)
    assert key(view, "ArrowRight") =~ "1 photo still without stars"
    click(view, "button", "Keep going")
    key(view, "4")
    assert key(view, "ArrowRight") =~ "All caught up!"

    click(view, "button", "Take a second look")
    assert key(view, "ArrowRight") =~ "taken a second look"
    click(view, "button", "Start again")
    assert has_element?(view, "button[aria-label='4 stars'][aria-pressed=true]")
  end
end
