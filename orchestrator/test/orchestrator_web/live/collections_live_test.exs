defmodule OrchestratorWeb.CollectionsLiveTest do
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Orchestrator.{Collections, Originals, Photos}
  alias Orchestrator.Collections.{Print, Type}
  alias Orchestrator.Photos.Original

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

  test "add to collections and a project, all at once on Save", %{conn: conn} do
    [rose, lily, tulip] = Enum.map(~w(rose lily tulip), &photo/1)
    {:ok, view, _} = live(conn, "/gallery?project=Flowers")
    change = &(view |> form("#collect-form", &1) |> render_change())
    save = &(view |> form("#collect-form", &1) |> render_submit())
    toggle = &(view |> element("#collect button[phx-value-id='#{&1.id}']") |> render_click())
    open = &(view |> element("#photo-#{&1.id} button", "Add to…") |> render_click())

    # One photo, into a new collection.
    open.(rose)
    assert render(view) =~ "No changes yet"
    assert change.(%{"name" => "Orange flowers"}) =~ "Not saved yet"
    save.(%{"name" => "Orange flowers", "type" => "print"})
    assert render(view) =~ "Added to “Orange flowers”."
    refute has_element?(view, "#collect")
    assert [%{type: :print} = orange] = Collections.list()

    # A name that's taken saves nothing, and keeps what was entered.
    early = collection("Early", [])
    open.(lily)
    toggle.(early)
    change.(%{"name" => "early"})
    assert save.(%{"name" => "early"}) =~ "already have a collection"
    assert Collections.items(early) == []
    assert has_element?(view, "#collect button[aria-checked=true]", "Early")

    # Closing it leaves everything alone.
    view |> element("#collect button", "Cancel") |> render_click()
    assert Collections.items(early) == []

    # A selection, where one is in already. Typed text survives ticking.
    for p <- [rose, lily], do: render_click(view, "toggle_select", %{"id" => "#{p.id}"})
    view |> element("button[phx-click=collect]:not([phx-value-id])") |> render_click()
    assert has_element?(view, "#collect button[aria-checked=mixed]", "1 of 2 in it")
    change.(%{"name" => "Later"})
    toggle.(orange)
    assert has_element?(view, "#collect input[name=name][value=Later]")
    assert has_element?(view, "#collect button[aria-checked=true]", "will be added")
    change.(%{"project" => "new"})
    save.(%{"name" => "Later", "new_project" => " Garden "})
    html = render(view)
    assert html =~ "Added to “Orange flowers”, “Later”. Now in the project “Garden”."
    refute html =~ "2 selected"
    assert Photos.count_photos(project: "Garden") == 2

    # In the full view, where typing a name mustn't reject the photo.
    render_click(view, "open_photo", %{"id" => "#{tulip.id}"})
    view |> element("#photo-viewer button", "Add to…") |> render_click()
    render_keydown(view, "viewer_key", %{"key" => "x"})
    assert Photos.get_photo!(tulip.id).curation_status != "rejected"
    toggle.(orange)
    toggle.(orange)
    assert render(view) =~ "No changes yet"
    save.(%{})
    assert render(view) =~ "Nothing changed."

    # Out again.
    {:ok, view, html} = live(conn, "/gallery?collection=#{orange.id}")
    assert html =~ "Showing <b class=\"text-ink\">2</b> of 3 photos"
    view |> element("#photo-#{rose.id} button", "Add to…") |> render_click()
    view |> element("#collect button[phx-value-id='#{orange.id}']") |> render_click()
    view |> form("#collect-form") |> render_submit()
    assert render(view) =~ "Took out of “Orange flowers”."
    refute has_element?(view, "#photo-#{rose.id}")
    render_click(view, "toggle_select", %{"id" => "#{lily.id}"})
    assert render_click(view, "bulk_take_out") =~ "No photos match all of that."
    assert Photos.count_photos() == 3
  end

  test "add photos from the collection's page", %{conn: conn} do
    [rose, lily] = Enum.map(~w(rose lily), &photo/1)
    set = collection("Early", [rose])
    {:ok, view, _} = live(conn, "/collections/#{set.id}")

    {:ok, view, html} =
      view |> element("a", "Add photos") |> render_click() |> follow_redirect(conn)

    assert html =~ "Adding to “Early”."
    assert has_element?(view, "#photo-#{rose.id} button[disabled]", "Already in it")
    # A click chooses the photo instead of opening it.
    view |> element("#photo-#{lily.id} button[aria-label^=Choose]") |> render_click()
    view |> element("#adding button", "Add (1)") |> render_click()
    assert render(view) =~ "Added 1 photo to “Early”."
    assert length(Collections.items(set)) == 2

    # Or photos first, and the name after.
    {:ok, view, _} = live(conn, "/gallery?add_to=new")
    render_click(view, "select_all")
    view |> element("#adding button", "Next (2)") |> render_click()
    view |> form("#collect-form", %{"name" => "Later"}) |> render_change()
    view |> form("#collect-form", %{"name" => "Later", "type" => "book"}) |> render_submit()
    {path, _} = assert_redirect(view)
    {:ok, _, html} = live(conn, path)
    assert html =~ "Later"
    assert html =~ "Book or zine"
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

          photo(name, %{
            source_path: path,
            file_path: path <> ".jpg",
            original: %Original{width: 6000, height: 4000, format: "tiff", bits: 16}
          })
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

      # A photo with its own size still follows the collection in the rest.
      render_click(view, "pick", %{"id" => ""})
      change.(%{"paper" => "glossy"})

      Originals.subscribe()
      render_click(view, "toggle_export")
      assert render(view) =~ "Comes with a spreadsheet"
      view |> form("#export-form") |> render_submit(%{"folder" => out})
      assert_receive {:originals, %{state: :done, failed: []}}, 2_000

      out = Path.join(out, "Hall way")

      assert File.read!(Path.join(out, "order.csv")) ==
               "\uFEFFFile,Copies,Size,Fit,Paper,Frame,Mat,Original,Pixels per inch\r\n" <>
                 ~s(a.tif,3,16 × 24 in,Fill the paper,Glossy,Oak,2 in mat,"6000 × 4000 TIFF, 16-bit",250\r\n) <>
                 ~s("b, two.tif",1,5 × 7 in,Fill the paper,Glossy,No frame,2 in mat,"6000 × 4000 TIFF, 16-bit",800\r\n)

      # Back to the same as the rest.
      render_click(view, "pick", %{"id" => "#{second.id}"})
      render_click(view, "print_like_rest")
      assert render(view) =~ "6 prints"
      render_click(view, "toggle_export")
      view |> form("#export-form") |> render_submit(%{"folder" => out})
      assert_receive {:originals, %{state: :done, copied: 0}}, 2_000
      assert "order (2).csv" in File.ls!(out)
    end

    test "the kind of file limits how well it prints" do
      print = struct!(Print, Print.root())
      tiff = %Original{width: 4000, height: 6000, format: "tiff"}
      jpeg = %{tiff | format: "jpeg"}
      at = &Print.quality(%{print | size: &1}, &2)

      assert for(s <- [:"8x12", :"16x24", :"24x36"], do: at.(s, tiff)) == [:best, :good, :fair]
      # 72 MB of pixels: no loss to see, some, and a lot. Good if it isn't known.
      for {bytes, quality} <- [
            {9_000_000, :best},
            {2_000_000, :good},
            {900_000, :fair},
            {nil, :good}
          ],
          do: assert(at.(:"8x12", %{jpeg | bytes: bytes}) == quality)

      assert at.(:"24x36", %{jpeg | bytes: 9_000_000}) == :fair
      assert Print.largest(print, %{jpeg | bytes: 900_000}) == nil
      assert at.(:"8x12", %{tiff | width: 800, height: 1200}) == :low
      assert at.(:"8x12", nil) == :unknown
      assert Print.largest(print, tiff) == :"20x30"
      assert Print.largest(print, %{tiff | width: 100, height: 100}) == nil
      # A square photo fills a long sheet by losing its sides.
      square = %{tiff | width: 2400, height: 2400}
      assert Print.ppi(%{print | size: :"8x12"}, square) == 200
      assert Print.ppi(%{print | size: :"8x12", fit: :whole}, square) == 300
    end

    test "prints are grouped by size and say what the original allows", %{conn: conn} do
      raw = %Original{width: 6000, height: 4000, format: "raw", bits: 14}
      small = %Original{width: 1500, height: 1000, format: "jpeg"}

      [old, web, lost] = [
        photo("old", %{original: raw}),
        photo("web", %{original: small}),
        photo("lost")
      ]

      {:ok, set} = collection("Hall", [old, web, lost]) |> Collections.update(%{type: :print})
      {:ok, view, _} = live(conn, "/collections/#{set.id}")
      assert has_element?(view, "#photo-#{old.id}", "Best quality")
      assert has_element?(view, "#photo-#{web.id}", "Too large for this file")
      assert has_element?(view, "#photo-#{lost.id}", "Quality unknown")
      assert render(view) =~ "1 photo won&#39;t look good this large."

      [_, item, _] = Collections.items(set)
      html = render_click(view, "pick", %{"id" => "#{item.id}"})
      assert html =~ "Prints well up to 5 × 7 in."
      assert has_element?(view, "#print-form option[disabled]", "24 × 36 in (too large)")
      view |> element("#print-panel button", "Use 5 × 7 in") |> render_click()
      assert has_element?(view, "#photo-#{web.id}", "Good quality")
      assert has_element?(view, "section h2", "5 × 7 in")
      assert has_element?(view, "section h2", "8 × 12 in")
      refute render(view) =~ "won&#39;t look good"
    end

    test "each type starts with its own export choices, until you change them", %{conn: conn} do
      set = collection("Show", [photo("a")])
      assert %{files: :originals, numbered: false} = Collections.export(set)
      {:ok, set} = Collections.update(set, %{type: :portfolio})
      assert %{files: :jpegs, numbered: true} = Collections.export(set)

      {:ok, view, _} = live(conn, "/collections/#{set.id}?export=1")
      view |> form("#export-form", %{"export" => %{"files" => "originals"}}) |> render_change()
      set = Collections.get(set.id)
      assert %{files: :originals, numbered: true} = Collections.export(set)
      {:ok, set} = Collections.update(set, %{type: :set})
      assert %{files: :originals} = Collections.export(set)
    end
  end
end
