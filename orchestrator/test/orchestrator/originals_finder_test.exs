defmodule Orchestrator.OriginalsFinderTest do
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Orchestrator.{FakeAiWorker, OriginalsFinder, Photos}

  @moduletag :tmp_dir
  @may "2025-05-09T10:00:00"

  setup do
    OriginalsFinder.subscribe()

    on_exit(fn ->
      OriginalsFinder.stop()
      OriginalsFinder.dismiss()
    end)
  end

  defp file(dir, path, content \\ "x") do
    path = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    path
  end

  defp photo(name, attrs \\ %{}) do
    base = %{file_path: "/library/#{name}.jpg", url: "/x.jpg", project: "P"}
    {:ok, photo} = Photos.create_photo(Map.merge(base, attrs))
    photo
  end

  defp dates(dates) do
    FakeAiWorker.start(%{
      "/api/v1/exif" => fn %{"file_path" => path} -> {200, %{"captured_at" => dates[path]}} end
    })
  end

  defp search(dir) do
    assert :ok = OriginalsFinder.start(dir)
    finished()
  end

  defp finished do
    assert_receive {:originals_finder, search}, 5_000
    if search.state in [:looking, :matching], do: finished(), else: search
  end

  defp source(photo), do: Photos.get_photo!(photo.id).source_path

  test "matches by name, and by date when there is one", %{tmp_dir: dir} do
    tif = file(dir, "Trip [1]/DSC_0001.TIF")
    file(dir, "Trip [1]/DSC_0001.JPG")
    file(dir, "Trip [1]/._DSC_0001.TIF")
    # The camera's numbers started over.
    old = file(dir, "2024/DSC_0002.NEF", "old")
    new = file(dir, "2025/DSC_0002.NEF", "newer")
    file(dir, "2024/DSC_0003.NEF", "one")
    file(dir, "2025/DSC_0003.NEF", "another")
    file(dir, "DSC_0004.NEF")
    dates(%{old => "2024-01-01T09:00:00", new => @may})

    plain = photo("dsc_0001")
    dated = photo("DSC_0002", %{captured_at: @may})
    # Imported second, so Fineshyt put a number after it.
    renamed = photo("DSC_0002_1", %{captured_at: "2024-01-01T09:00:00"})
    unsure = photo("DSC_0003")
    other_date = photo("DSC_0004_1", %{captured_at: @may})
    gone = photo("DSC_9999")
    there = photo("DSC_0005", %{source_path: file(dir, "elsewhere.nef")})

    result = search(dir)
    assert %{state: :done, total: 6, found: 3, unsure: 2, not_found: 1} = result
    assert source(plain) == tif
    assert source(dated) == new
    assert source(renamed) == old
    for photo <- [unsure, other_date, gone], do: assert(source(photo) == nil)
    assert source(there) == there.source_path
  end

  test "reads the details of originals it already knew", %{tmp_dir: dir} do
    original = %{"width" => 60, "height" => 40, "format" => "tiff"}
    FakeAiWorker.start(%{"/api/v1/exif" => {200, %{"original" => original}}})
    known = photo("a", %{source_path: file(dir, "a.tif")})

    assert %{state: :done, total: 0} = search(dir)
    assert %{width: 60, format: "tiff"} = Photos.get_photo!(known.id).original
  end

  test "an empty file is never the original", %{tmp_dir: dir} do
    file(dir, "a.tif", "")
    nef = file(dir, "a.nef")
    dates(%{})
    photo = photo("a")

    assert %{found: 1} = search(dir)
    assert source(photo) == nef
  end

  test "a photo whose file moved is found again", %{tmp_dir: dir} do
    moved = photo("a", %{source_path: "/unplugged/a.tif"})
    path = file(dir, "new place/a.tif")
    assert %{found: 1} = search(dir)
    assert source(moved) == path
  end

  test "waits for the AI part rather than guessing", %{tmp_dir: dir} do
    FakeAiWorker.start(%{"/api/v1/exif" => {503, %{"detail" => "loading"}}})
    file(dir, "a.tif")
    photo = photo("a", %{captured_at: @may})
    assert %{state: :not_ready} = search(dir)
    assert source(photo) == nil
  end

  test "the export window says when originals are needed, and updates", %{
    conn: conn,
    tmp_dir: dir
  } do
    photo("a")
    file(dir, "a.tif")
    {:ok, view, _} = live(conn, "/projects?p=P&export=1")
    html = render_async(view, 2_000)
    assert html =~ "0 of 1 photo can be exported right now."
    assert html =~ "1 photo came in before Fineshyt kept track"
    assert has_element?(view, "#export-form button[type=submit][disabled]")

    search(dir)
    assert render_async(view, 2_000) =~ "All 1 photo can be exported."
    assert render(view) =~ "Found 1 of 1 photo"
  end
end
