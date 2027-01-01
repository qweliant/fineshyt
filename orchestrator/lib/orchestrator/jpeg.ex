defmodule Orchestrator.Jpeg do
  @moduledoc "Reads a JPEG's size from its header, without decoding it."

  @doc "`{width, height}`, or `nil` if the file isn't there or isn't a JPEG."
  def size(path) when is_binary(path) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        case :file.pread(file, 0, 2) do
          {:ok, <<0xFF, 0xD8>>} -> segment(file, 2)
          _ -> nil
        end
      after
        :file.close(file)
      end
    else
      _ -> nil
    end
  end

  def size(_), do: nil

  # Start-of-frame markers hold the size. C4, C8 and CC are something else.
  defp segment(file, at) do
    case :file.pread(file, at, 9) do
      {:ok, <<0xFF, sof, _length::16, _bits, height::16, width::16>>}
      when sof in 0xC0..0xCF and sof not in [0xC4, 0xC8, 0xCC] ->
        {width, height}

      {:ok, <<0xFF, marker, length::16, _::binary>>} when marker != 0xFF and length >= 2 ->
        segment(file, at + 2 + length)

      {:ok, <<0xFF, 0xFF, _::binary>>} ->
        segment(file, at + 1)

      _ ->
        nil
    end
  end
end
