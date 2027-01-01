defmodule OrchestratorWeb.CollectionsLiveTest do
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Orchestrator.{Collections, Originals, Photos}

  defp photo(name, attrs \\ %{}) do
    base = %{file_path: "/x/#{name}.jpg", url: "/uploads/#{name}.jpg", project: "Flowers"}
    {:ok, photo} = Photos.create_photo(Map.merge(base, attrs))
    photo
  end

  defp collection(name, photos) do
    {:ok, collection} = Collections.create(%{name: name})
    Collections.add(collection, Enum.map(photos, & &1.id))
    collection
  end

  test "pick photos in the gallery, in one collection or several", %{conn: conn} do
    [rose, lily, tulip] = Enum.map(~w(rose lily tulip), &photo/1)
    {:ok, view, _} = live(conn, "/gallery?project=Flowers")

    pick = fn photos, name ->
      for p <- photos, do: render_click(view, "toggle_select", %{"id" => "#{p.id}"})
      view |> form("#collect-form", %{"name" => name}) |> render_submit()
    end

    assert pick.([rose], "  ") =~ "Type a name"
    render_click(view, "clear_selection")
    assert pick.([rose, lily], "Orange flowers") =~ "Added 2 photos to “Orange flowers”"
    # Capitals don't make another one, and a photo isn't added twice.
    html = pick.([lily, tulip], "orange FLOWERS")
    assert html =~ "Added 1 photo to “Orange flowers”. 1 already there."
    pick.([rose], "For the blog")

    assert [%{count: 1}, %{count: 3, projects: ["Flowers"]}] = Collections.list_with_covers()
    # They're still in their project.
    assert Photos.count_photos(project: "Flowers") == 3

    # Narrow the gallery to one, and take a photo out.
    [_, orange] = Collections.list()
    html = render_click(view, "set_collection_filter", %{"collection" => "#{orange.id}"})
    assert html =~ "3 photos"
    render_click(view, "toggle_select", %{"id" => "#{tulip.id}"})
    assert render_click(view, "bulk_take_out") =~ "2 photos"
    assert has_element?(view, ~s(a[href="/collections/#{orange.id}?export=1"]))
  end

  test "create, describe, rename and delete", %{conn: conn} do
    {:ok, view, _} = live(conn, "/collections")
    create = &(view |> form("#new-collection", %{"name" => &1}) |> render_submit())
    assert create.(" ") =~ "Give it a name."
    {:ok, view, _} = create.("Early work") |> follow_redirect(conn)
    assert render(view) =~ "Nothing here yet"

    render_click(view, "edit")
    form = form(view, "#edit-collection", %{"name" => "Early", "note" => "2019 to 2021"})
    html = render_submit(form)
    assert html =~ "2019 to 2021"

    collection("Later", [])
    render_click(view, "edit")
    form = form(view, "#edit-collection", %{"name" => "LATER"})
    assert render_submit(form) =~ "already have a collection"

    {:ok, _, html} = render_click(view, "delete") |> follow_redirect(conn)
    assert html =~ "Deleted “Early”"
    assert [%{name: "Later"}] = Collections.list()
  end

  test "shows its photos, without rejected or deleted ones", %{conn: conn} do
    [a, b, c, d] = Enum.map(~w(a b c d), &photo/1)
    early = collection("Early", [d, c, b, a])
    Photos.reject_photo(a.id)
    Orchestrator.Repo.delete!(b)

    {:ok, view, html} = live(conn, "/collections/#{early.id}")
    assert html =~ "2 photos"
    # In the order they were picked.
    assert Enum.map(Collections.photos(early), & &1.id) == [d.id, c.id]
    view |> element("#photo-#{c.id} button", "Take out") |> render_click()
    assert render(view) =~ "1 photo"

    {:ok, _, html} = live(conn, "/projects?p=Flowers")
    assert html =~ "/collections/#{early.id}"
    assert {:error, {:live_redirect, %{to: "/collections"}}} = live(conn, "/collections/999999")
  end

  @tag :tmp_dir
  test "exports only its own photos", %{conn: conn, tmp_dir: dir} do
    [camera, out] = for name <- ~w(camera out), do: Path.join(dir, name)
    Enum.each([camera, out], &File.mkdir_p!/1)

    [a, _] =
      for name <- ~w(a b) do
        path = Path.join(camera, name <> ".tif")
        File.write!(path, name)
        photo(name, %{source_path: path})
      end

    prints = collection("Prints", [a])
    Originals.subscribe()
    {:ok, view, _} = live(conn, "/collections/#{prints.id}?export=1")
    view |> form("#export-form") |> render_submit(%{"folder" => out})
    assert_receive {:originals, %{state: :done, name: "Prints"}}, 2_000
    assert render(view) =~ "Finished exporting “Prints”"
    refute has_element?(view, "#export-form")
    assert File.ls!(out) == ["a.tif"]
  end
end
