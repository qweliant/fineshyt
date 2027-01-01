defmodule Orchestrator.OriginalsTest do
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Orchestrator.{Facet, Originals, Photos}
  alias Orchestrator.Collections.Export

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    [camera, other, out] = for name <- ~w(camera other out), do: Path.join(dir, name)
    Enum.each([camera, other, out], &File.mkdir_p!/1)
    Originals.subscribe()

    on_exit(fn ->
      Originals.stop()
      Originals.dismiss()
    end)

    %{camera: camera, other: other, parent: out, out: Path.join(out, "Print")}
  end

  defp original(dir, name, content, attrs \\ %{}) do
    path = Path.join(dir, name)
    File.write!(path, content)
    File.touch!(path, 1_600_000_000)
    photo(path, attrs)
    path
  end

  defp photo(path, attrs) do
    base = %{file_path: "/x/#{System.unique_integer()}.jpg", url: "/x.jpg", project: "Print"}
    {:ok, _} = Photos.create_photo(Map.merge(Map.put(base, :source_path, path), attrs))
  end

  defp export(folder, choices \\ %{}) do
    options = [export: Facet.cascade(Export, [choices])]
    assert :ok = Originals.start("Print", [project: "Print"], folder, options)
    finished()
  end

  defp finished do
    assert_receive {:originals, export}, 2_000
    if export.state == :running, do: finished(), else: export
  end

  test "copies originals and their edits, and never overwrites", ctx do
    first = original(ctx.camera, "a.tif", "first")
    File.write!(Path.join(ctx.camera, "a.xmp"), "edits")
    File.chmod!(first, 0o444)
    # Another camera's photo with the same name and size.
    second = original(ctx.other, "a.tif", "other")
    File.touch!(second, 1_500_000_000)
    original(ctx.camera, "no.tif", "x", %{curation_status: "rejected"})
    original(ctx.camera, "else.tif", "x", %{project: "Other"})
    photo(Path.join(ctx.camera, "unplugged.tif"), %{})
    File.mkdir_p!(ctx.out)
    File.write!(Path.join(ctx.out, "a.xmp"), "newer edits")

    assert %{state: :done, copied: 2, missing: ["unplugged.tif"], failed: []} = export(ctx.parent)
    assert Enum.sort(File.ls!(ctx.out)) == ["a (2).tif", "a.tif", "a.xmp"]
    assert File.read!(Path.join(ctx.out, "a.tif")) == "first"
    assert File.read!(Path.join(ctx.out, "a (2).tif")) == "other"
    assert File.read!(Path.join(ctx.out, "a.xmp")) == "newer edits"
    # Ready to edit, even from a write-protected card.
    assert File.stat!(Path.join(ctx.out, "a.tif")).access == :read_write

    # Again: nothing new. After an edit: the edit stays, and the original is added.
    assert %{copied: 0, already_there: 2} = export(ctx.parent)
    File.write!(Path.join(ctx.out, "a.tif"), "touched up")
    assert %{copied: 1, already_there: 1} = export(ctx.parent)
    assert File.read!(Path.join(ctx.out, "a.tif")) == "touched up"
    assert File.read!(Path.join(ctx.out, "a (3).tif")) == "first"

    # Choosing the folder it made carries on in there.
    assert %{copied: 0, already_there: 2, folder: folder} = export(ctx.out)
    assert folder == ctx.out
  end

  test "stars, numbers, small JPEGs, and what's ready", ctx do
    library = Path.join(ctx.parent, "library.jpg")
    File.write!(library, "small")
    original(ctx.camera, "ok.tif", "o", %{user_rating: 3})
    original(ctx.camera, "good.tif", "g", %{user_rating: 4, file_path: library})
    photo(nil, %{user_rating: 5, file_path: library})

    choices = Facet.cascade(Export, [%{stars: :four, numbered: true}])
    check = Originals.check([project: "Print"], choices)
    assert check == %{total: 2, ready: 1, unknown: 1, away: 0}

    export(ctx.parent, %{stars: :four, numbered: true})
    assert File.ls!(ctx.out) == ["01 good.tif"]

    File.rm_rf!(ctx.out)
    assert %{copied: 2, missing: []} = export(ctx.parent, %{stars: :four, files: :jpegs})
    assert Enum.sort(File.ls!(ctx.out)) == ["good.jpg", "library.jpg"]
  end

  test "folder names work on every computer" do
    names = %{"Hall/way: 1?" => "Hall way 1", "con" => "con_", " .. " => "Photos", "Été" => "Été"}
    for {name, folder} <- names, do: assert(Originals.target("/a", name) == "/a/" <> folder)
  end

  test "says when it doesn't know where an original is", %{conn: conn} do
    photo(nil, %{})
    {:ok, view, _} = live(conn, "/projects?p=Print&export=1")
    html = render_async(view, 2_000)
    assert html =~ "0 of 1 photo can be exported right now."
    assert has_element?(view, "#export-check", "the original of 1 photo is")
    assert has_element?(view, "#export-form button[type=submit][disabled]")
  end

  test "exports from the project page", %{conn: conn} = ctx do
    original(ctx.camera, "a.tif", "first")
    photo("/unplugged/b.tif", %{})
    {:ok, view, html} = live(conn, "/projects?p=Print")
    assert html =~ "2 photos"
    view |> element("button", "Export") |> render_click()
    assert render_async(view, 2_000) =~ "1 of 2 photos can be exported right now."
    assert render(view) =~ "1 photo can&#39;t be reached"

    # Filtering the gallery by project offers it too.
    {:ok, view, _} = live(conn, "/gallery")
    refute has_element?(view, "[phx-click=open_export]")
    view |> form("#narrow", project: "=Print") |> render_change()
    view |> element("[phx-click=open_export]") |> render_click()

    form = form(view, "#export-form")
    assert render_submit(form, %{"folder" => "/no/such/folder"}) =~ "folder doesn&#39;t exist"
    stars = %{"export" => %{"stars" => "four"}}
    render_change(form, stars)
    assert render_submit(form, %{"folder" => ctx.parent}) =~ "4 stars or more"
    render_change(form, %{"export" => %{"stars" => "any"}})
    assert render_change(form, %{"folder" => ctx.parent}) =~ ctx.out
    render_submit(form, %{"folder" => ctx.parent})
    finished()

    html = render(view)
    assert html =~ "Finished exporting"
    assert html =~ "1 photo exported"
    assert html =~ "b.tif"
    refute has_element?(view, "#export-form")
    assert File.ls!(ctx.out) == ["a.tif"]

    # Still there after leaving the page.
    {:ok, _, html} = live(conn, "/projects")
    assert html =~ "Finished exporting"
  end

  test "exports just the selected photos", %{conn: conn} = ctx do
    original(ctx.camera, "a.tif", "a", %{subject: "A"})
    original(ctx.camera, "b.tif", "b", %{subject: "B"})
    [%{id: id}] = Photos.list_photos(search: "B")
    {:ok, view, _} = live(conn, "/gallery")
    render_click(view, "toggle_select", %{"id" => "#{id}"})
    view |> element("[phx-click=open_export]") |> render_click()
    view |> form("#export-form") |> render_submit(%{"folder" => ctx.parent})
    finished()
    assert File.ls!(Path.join(ctx.parent, "Selected photos")) == ["b.tif"]
  end
end
