defmodule Orchestrator.Uploads do
  @moduledoc """
  Where converted JPEGs live on disk.

  `STATIC_UPLOADS_DIR` (the `:uploads_dir` app env) wins; otherwise it's the
  release's own `priv/static/uploads`. The endpoint serves `/uploads/*`
  straight from `dir/0`.

  This used to be a symlink inside `priv/` pointing at the configured dir.
  That can't work in an installed app: the release tree is read-only
  (Program Files, an AppImage, a mounted .dmg), and creating symlinks on
  Windows needs admin rights on top.
  """

  import Ecto.Query

  alias Orchestrator.Photos.Photo

  @doc "Absolute path of the uploads directory."
  def dir do
    configured() || Path.join([:code.priv_dir(:orchestrator), "static", "uploads"])
  end

  @doc "Absolute path of `basename` inside the uploads directory."
  def path(basename), do: Path.join(dir(), basename)

  @doc "Create the configured directory. The `priv/` default is left alone."
  def ensure_dir! do
    if dir = configured(), do: File.mkdir_p!(dir)
    :ok
  end

  @doc """
  Repoint rows that were stored through the old in-release symlink
  (`.../lib/orchestrator-<vsn>/priv/static/uploads/x.jpg`) at `dir/0`.

  Only touches a row when the JPEG really is in `dir/0` and no other row
  already claims that path (`file_path` is unique). No-op unless an uploads
  dir is configured, so Docker, which still reads through `priv/`, is
  unaffected. Returns the number of rows updated.
  """
  def relocate_release_paths(repo) do
    if configured() do
      from(p in Photo,
        where: like(p.file_path, "%/lib/orchestrator-%/priv/static/uploads/%"),
        select: {p.id, p.file_path}
      )
      |> repo.all()
      |> Enum.count(fn {id, old} -> relocate(repo, id, old, path(Path.basename(old))) end)
    else
      0
    end
  end

  defp relocate(repo, id, old, new) do
    if new != old and File.regular?(new) and
         not repo.exists?(from p in Photo, where: p.file_path == ^new) do
      repo.update_all(from(p in Photo, where: p.id == ^id), set: [file_path: new])
      true
    else
      false
    end
  end

  # Path.expand also turns Windows backslashes into the forward slashes the
  # rest of the code builds and compares paths with.
  defp configured do
    case Application.get_env(:orchestrator, :uploads_dir) do
      dir when is_binary(dir) and dir != "" -> Path.expand(dir)
      _ -> nil
    end
  end
end
