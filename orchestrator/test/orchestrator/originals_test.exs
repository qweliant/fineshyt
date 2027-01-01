defmodule Orchestrator.OriginalsTest do
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Orchestrator.{Originals, Photos}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    [camera, other, out] = for name <- ~w(camera other out), do: Path.join(dir, name)
    Enum.each([camera, other, out], &File.mkdir_p!/1)
    Originals.subscribe()
    on_exit(fn -> Originals.stop() end)
    %{camera: camera, other: other, out: out}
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

  defp export(folder, stars \\ nil) do
    assert :ok = Originals.start("Print", [project: "Print", stars: stars], folder)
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
    File.write!(Path.join(ctx.out, "a.xmp"), "newer edits")

    assert %{state: :done, copied: 2, missing: ["unplugged.tif"], failed: []} = export(ctx.out)
    assert Enum.sort(File.ls!(ctx.out)) == ["a (2).tif", "a.tif", "a.xmp"]
    assert File.read!(Path.join(ctx.out, "a.tif")) == "first"
    assert File.read!(Path.join(ctx.out, "a (2).tif")) == "other"
    assert File.read!(Path.join(ctx.out, "a.xmp")) == "newer edits"
    # Ready to edit, even from a write-protected card.
    assert File.stat!(Path.join(ctx.out, "a.tif")).access == :read_write

    # Again: nothing new. After an edit: the edit stays, and the original is added.
    assert %{copied: 0, already_there: 2} = export(ctx.out)
    File.write!(Path.join(ctx.out, "a.tif"), "touched up")
    assert %{copied: 1, already_there: 1} = export(ctx.out)
    assert File.read!(Path.join(ctx.out, "a.tif")) == "touched up"
    assert File.read!(Path.join(ctx.out, "a (3).tif")) == "first"

    # Exporting to where they already are changes nothing.
    before = File.ls!(ctx.camera)
    export(ctx.camera)
    assert "a.tif" in before and File.read!(first) == "first"
  end

  test "can be limited to 4 stars and up", ctx do
    original(ctx.camera, "good.tif", "g", %{user_rating: 4})
    original(ctx.camera, "ok.tif", "o", %{user_rating: 3})
    export(ctx.out, "4")
    assert File.ls!(ctx.out) == ["good.tif"]
  end

  test "exports from the project page", %{conn: conn} = ctx do
    original(ctx.camera, "a.tif", "first")
    photo("/unplugged/b.tif", %{})
    {:ok, view, html} = live(conn, "/projects?p=Print")
    assert html =~ "2 photos"
    view |> element("button", "Export originals") |> render_click()
    assert has_element?(view, "#export-form")

    # Filtering the gallery by project offers it too, straight to the form.
    {:ok, view, _} = live(conn, "/gallery")
    refute has_element?(view, "a", "Export originals")
    render_click(view, "set_project_filter", %{"project" => "Print"})
    link = element(view, "a", "Export originals")
    {:ok, view, _} = link |> render_click() |> follow_redirect(conn)

    form = form(view, "#export-form")
    assert render_submit(form, %{"folder" => "/no/such/folder"}) =~ "folder doesn&#39;t exist"
    assert render_submit(form, %{"folder" => ctx.out, "stars" => "4"}) =~ "4 stars or more"
    render_submit(form, %{"folder" => ctx.out, "stars" => ""})
    finished()

    html = render(view)
    assert html =~ "Finished exporting"
    assert html =~ "1 photo copied"
    assert html =~ "b.tif"
    assert File.ls!(ctx.out) == ["a.tif"]

    # Still there after leaving the page.
    {:ok, _, html} = live(conn, "/projects")
    assert html =~ "Finished exporting"
  end
end
