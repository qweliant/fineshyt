defmodule Orchestrator.UploadsTest do
  use OrchestratorWeb.ConnCase, async: false

  alias Orchestrator.{Photos.Photo, Repo, Uploads}

  @old_dir "/Applications/Fineshyt.app/Contents/Resources/phoenix/lib/orchestrator-0.1.0/priv/static/uploads"

  setup do
    dir = Path.join(System.tmp_dir!(), "fineshyt uploads #{System.unique_integer([:positive])}")
    previous = Application.get_env(:orchestrator, :uploads_dir)
    Application.put_env(:orchestrator, :uploads_dir, dir)
    Uploads.ensure_dir!()

    on_exit(fn ->
      Application.put_env(:orchestrator, :uploads_dir, previous)
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  defp insert(path),
    do: Repo.insert!(%Photo{file_path: path, url: "/uploads/" <> Path.basename(path)})

  test "serves photos from the configured dir", %{conn: conn, dir: dir} do
    File.write!(Path.join(dir, "a.jpg"), "jpeg")
    assert conn |> get("/uploads/a.jpg") |> response(200) == "jpeg"
  end

  test "falls back to priv when unset" do
    for unset <- [nil, ""] do
      Application.put_env(:orchestrator, :uploads_dir, unset)
      assert String.ends_with?(Uploads.dir(), "priv/static/uploads")
    end
  end

  test "relocates only old release paths whose file exists and is unclaimed", %{dir: dir} do
    for name <- ~w(moved.jpg claimed.jpg), do: File.write!(Path.join(dir, name), "x")

    moved = insert(@old_dir <> "/moved.jpg")
    missing = insert(@old_dir <> "/missing.jpg")
    duplicate = insert(@old_dir <> "/claimed.jpg")
    insert(Uploads.path("claimed.jpg"))
    unrelated = insert("/elsewhere/priv/static/uploads/moved.jpg")

    assert Uploads.relocate_release_paths(Repo) == 1
    assert Repo.reload!(moved).file_path == Uploads.path("moved.jpg")

    for row <- [missing, duplicate, unrelated],
        do: assert(Repo.reload!(row).file_path == row.file_path)

    assert Uploads.relocate_release_paths(Repo) == 0
  end
end
