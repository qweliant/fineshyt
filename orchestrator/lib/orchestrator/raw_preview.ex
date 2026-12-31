defmodule Orchestrator.RawPreview do
  @moduledoc """
  The finished JPEG a camera stores inside its RAW file, read with LibRaw.

  It takes a fraction of a second instead of the several that developing the
  RAW does, and has the colors the photographer saw on the camera.

  LibRaw is only a dev/test dependency for now: it needs a system library that
  the packaged apps don't bundle. Without it, or for a file without a usable
  preview, `fetch/1` returns `:none` and the AI worker develops the RAW.
  """

  @compile {:no_warn_undefined, LibRaw}

  @raw_exts ~w(.cr2 .cr3 .nef .arw .dng .raf .orf .rw2 .pef .srw .x3f .3fr .erf .mef .mos .nrw .raw)
  # What the library keeps. A smaller preview would have to be enlarged.
  @min_edge 1440

  def raw_exts, do: @raw_exts

  def raw?(path), do: String.downcase(Path.extname(path)) in @raw_exts

  @doc """
  `{:ok, %{jpeg: binary, rotate: degrees, captured_at: iso8601 | nil}}` or `:none`.
  `rotate` is counter-clockwise, and still has to be applied.
  """
  def fetch(path) do
    with true <- raw?(path) and Code.ensure_loaded?(LibRaw),
         {:ok, %{format: :jpeg, width: w, height: h, data: jpeg}}
         when is_integer(w) and is_integer(h) and max(w, h) >= @min_edge <-
           LibRaw.thumbnail(path),
         {:ok, meta} <- LibRaw.metadata(path) do
      {:ok,
       %{
         jpeg: jpeg,
         rotate: rotate(meta.orientation),
         captured_at: meta.captured_at && NaiveDateTime.to_iso8601(meta.captured_at)
       }}
    else
      _ -> :none
    end
  end

  # LibRaw's own codes, not EXIF's.
  defp rotate(3), do: 180
  defp rotate(5), do: 90
  defp rotate(6), do: 270
  defp rotate(_), do: 0
end
