defmodule OrchestratorWeb.CollectionsLiveTest do
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Orchestrator.{Collections, Originals, Photos}
  alias Orchestrator.Collections.Type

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
    assert Enum.map(Collections.items(early), & &1.photo.id) == [d.id, c.id]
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

  describe "types" do
    test "every type's page works, and changing type keeps what you entered", %{conn: conn} do
      [a, b] = Enum.map(~w(a b), &photo/1)
      set = collection("Flowers", [a, b])

      for type <- Type.all() do
        {:ok, set} = Collections.update(set, %{type: type.id})
        [first, _] = Collections.items(set)
        {:ok, view, html} = live(conn, "/collections/#{set.id}")
        assert html =~ ~s(id="photo-#{a.id}")
        assert has_element?(view, "#print-form") == :frame in type.tools
        assert has_element?(view, "[phx-click=toggle_done]") == :checklist in type.tools
        assert has_element?(view, "[phx-click=move]") == :arrange in type.tools

        if :caption in type.tools do
          html =
            view |> form("#caption-#{first.id}", %{caption: "From #{type.id}"}) |> render_change()

          assert html =~ type.caption
        end
      end

      assert [%{caption: "From client"}, _] = Collections.items(set)
    end

    test "chosen when creating or later", %{conn: conn} do
      {:ok, view, _} = live(conn, "/collections")
      form = form(view, "#new-collection", %{"name" => "Hallway", "type" => "print"})
      {:ok, view, _} = form |> render_submit() |> follow_redirect(conn)
      render_click(view, "edit")
      html = view |> form("#edit-collection", %{"type" => "wall"}) |> render_submit()
      assert html =~ "Exhibition"
      assert [%{type: :wall}] = Collections.list()
    end

    test "photos can be arranged and ticked off", %{conn: conn} do
      [a, b, c] = Enum.map(~w(a b c), &photo/1)
      set = collection("Show", [a, b, c])
      order = fn -> for item <- Collections.items(set), do: item.photo_id end
      [_, _, last] = Collections.items(set)

      {:ok, _} = Collections.update(set, %{type: :portfolio})
      {:ok, view, _} = live(conn, "/collections/#{set.id}")

      for step <- ["-1", "-1", "-1"],
          do: render_click(view, "move", %{"id" => "#{last.id}", "step" => step})

      assert order.() == [c.id, a.id, b.id]
      d = photo("d")
      Collections.add(set, [d.id])
      assert List.last(order.()) == d.id

      {:ok, _} = Collections.update(set, %{type: :edit})
      {:ok, view, _} = live(conn, "/collections/#{set.id}")
      assert render_click(view, "toggle_done", %{"id" => "#{last.id}"}) =~ "1 edited"
    end

    @tag :tmp_dir
    test "prints: one look for all, exceptions, and an order sheet", %{conn: conn, tmp_dir: dir} do
      [camera, out] = for name <- ~w(camera out), do: Path.join(dir, name)
      Enum.each([camera, out], &File.mkdir_p!/1)
      # A header is enough: 300 wide and 200 tall.
      jpeg = <<0xFF, 0xD8, 0xFF, 0xE0, 4::16, 0, 0, 0xFF, 0xC0, 17::16, 8, 200::16, 300::16>>

      [a, b] =
        for name <- ["a.tif", "b, two.tif"] do
          path = Path.join(camera, name)
          File.write!(path, name)
          File.write!(path <> ".jpg", jpeg)
          photo(name, %{source_path: path, file_path: path <> ".jpg"})
        end

      {:ok, set} = collection("Hall/way", [a, b]) |> Collections.update(%{type: :print})
      {:ok, view, _} = live(conn, "/collections/#{set.id}")
      change = &(view |> form("#print-form", %{"print" => &1}) |> render_change())
      html = change.(%{"size" => "16x24", "frame" => "oak", "mat" => "2", "copies" => "3"})
      assert html =~ "6 prints"
      # Turned sideways for a wide photo: 24 + 2 × (2 mat + 0.75 frame).
      assert html =~ ~s(viewBox="0 0 29.5 21.5")

      # Something you can't order changes nothing.
      change.(%{"copies" => "0"})
      assert render(view) =~ "6 prints"

      [_, second] = Collections.items(set)
      render_click(view, "pick", %{"id" => "#{second.id}"})
      change.(%{"size" => "5x7", "frame" => "none", "copies" => "1"})
      assert render(view) =~ "4 prints"

      Originals.subscribe()
      render_click(view, "toggle_export")
      assert render(view) =~ "An order sheet goes with them."
      view |> form("#export-form") |> render_submit(%{"folder" => out})
      assert_receive {:originals, %{state: :done, failed: []}}, 2_000

      assert File.read!(Path.join(out, "Hall way order.csv")) ==
               "\uFEFFFile,Copies,Size,Fit,Paper,Frame,Mat\r\n" <>
                 "a.tif,3,16 × 24 in,Fill the paper,Matte,Oak,2 in mat\r\n" <>
                 ~s("b, two.tif",1,5 × 7 in,Fill the paper,Matte,No frame,2 in mat\r\n)

      # Back to the same as the rest.
      render_click(view, "print_like_rest")
      assert render(view) =~ "6 prints"
      render_click(view, "toggle_export")
      view |> form("#export-form") |> render_submit(%{"folder" => out})
      assert_receive {:originals, %{state: :done, copied: 0}}, 2_000
      assert "Hall way order (2).csv" in File.ls!(out)
    end
  end
end
