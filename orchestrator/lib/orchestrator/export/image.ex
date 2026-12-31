defmodule Orchestrator.Export.Image do
  @moduledoc """
  Image probing + WebP derivative encoding for `mix fineshyt.export`.

  ## Why `cwebp` and not the ai_worker

  The exporter reads `Photo.file_path`, which is *already* a JPEG — the
  RAW/HEIC/TIFF decode happened upstream in
  `Orchestrator.Workers.ConversionWorker` calling the Python ai_worker's
  `/api/v1/convert`. By export time there is no RAW left to decode, so the
  one thing the Python side uniquely provides (rawpy) is not needed. Routing
  through the ai_worker would instead require a running FastAPI service, a
  ~1.2 GB torch/CLIP dependency tree, and streaming every JPEG over HTTP —
  all to reach Pillow's WebP encoder. `cwebp` is a single binary that does
  exactly this job, so the export task stays runnable from a cold checkout.

  Trade-off accepted: `cwebp` cannot decode RAW. If `file_path` ever points
  at a RAW file (it does not today — the schema keeps the original at
  `source_path`) encoding fails loudly for that photo rather than silently
  producing garbage.

  ## Probing happens in-process

  Dimensions are parsed straight out of file headers rather than shelled out
  to `identify`/`exiftool`: no extra binary to install, and the manifest's
  `width`/`height` must describe the *derivative*, so they are read back from
  the WebP that was actually written instead of trusted from the resize
  arguments that were requested.
  """

  import Bitwise

  @cwebp_env "CWEBP_BIN"

  # Start-of-frame markers. Everything in 0xC0..0xCF is an SOF *except*
  # DHT (C4), JPG (C8) and DAC (CC).
  @sof_markers [0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF]

  # Markers that stand alone — no length field follows them.
  @standalone_markers [0x01, 0xD0, 0xD1, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9]

  # Enough for JPEG header segments (EXIF APP1 included) and for a whole
  # WebP thumb. Reading a 50 MB original to find a 2-byte width would not be.
  @head_bytes 262_144

  @doc """
  Locate the `cwebp` binary.

  Honours `#{@cwebp_env}`, then `PATH`, then the Homebrew location. Returns
  an error tuple rather than raising so the task can print one actionable
  message instead of a stacktrace per photo.

  A `#{@cwebp_env}` that points nowhere is an error rather than a fallback:
  someone who set it meant that binary, and quietly encoding with a
  different one would produce derivatives they did not ask for.
  """
  @spec cwebp_path() ::
          {:ok, String.t()} | {:error, :cwebp_not_found | {:cwebp_bad_env, String.t()}}
  def cwebp_path do
    case System.get_env(@cwebp_env) do
      nil ->
        search_path()

      "" ->
        search_path()

      override ->
        if File.exists?(override), do: {:ok, override}, else: {:error, {:cwebp_bad_env, override}}
    end
  end

  defp search_path do
    [System.find_executable("cwebp"), "/opt/homebrew/bin/cwebp"]
    |> Enum.find(fn p -> is_binary(p) and File.exists?(p) end)
    |> case do
      nil -> {:error, :cwebp_not_found}
      path -> {:ok, path}
    end
  end

  @doc """
  Read `{width, height}` from an image file's header.

  Supports JPEG, PNG and WebP — JPEG because that is what `file_path` holds,
  PNG because screenshot imports land there too, WebP to read back our own
  output.
  """
  @spec dimensions(Path.t()) :: {:ok, {pos_integer(), pos_integer()}} | {:error, term()}
  def dimensions(path) do
    with {:ok, head} <- read_head(path) do
      case head do
        <<0xFF, 0xD8, rest::binary>> ->
          jpeg_dimensions(rest)

        <<137, 80, 78, 71, 13, 10, 26, 10, _len::32, "IHDR", w::32, h::32, _::binary>> ->
          {:ok, {w, h}}

        <<"RIFF", _size::little-32, "WEBP", rest::binary>> ->
          webp_dimensions(rest)

        _ ->
          {:error, :unrecognized_format}
      end
    end
  end

  @doc """
  Read the EXIF `Orientation` tag (274) from a JPEG.

  Returns `1` ("no rotation") when the tag is absent, which is the right
  assumption for a file that never recorded one. Anything other than 1 means
  the pixels need rotating to display correctly — something `cwebp` cannot
  do — so callers surface it rather than silently shipping a sideways photo.
  """
  @spec orientation(Path.t()) :: {:ok, 1..8} | {:error, term()}
  def orientation(path) do
    with {:ok, head} <- read_head(path) do
      case head do
        <<0xFF, 0xD8, rest::binary>> -> {:ok, jpeg_orientation(rest)}
        _ -> {:ok, 1}
      end
    end
  end

  @doc """
  Compute derivative dimensions that fit inside `max_edge` without upscaling.

  §4 of the bridge spec: "Never upscale — a source smaller than 2400px is
  re-encoded at native size." `cwebp -resize` happily enlarges (verified:
  a 1440x960 source with `-resize 2400 0` comes out 2400x1600), so the clamp
  has to live here.
  """
  @spec fit({pos_integer(), pos_integer()}, pos_integer()) :: {pos_integer(), pos_integer()}
  def fit({w, h}, max_edge) when w > 0 and h > 0 and max_edge > 0 do
    longest = max(w, h)

    if longest <= max_edge do
      {w, h}
    else
      scale = max_edge / longest
      {max(1, round(w * scale)), max(1, round(h * scale))}
    end
  end

  @doc """
  Encode `src` to a WebP at `dest`, fitted to `max_edge` at `quality`.

  Returns dimensions and byte size read back **from the file that was
  written**, not from the arguments that were passed in.

  `-metadata none` is passed explicitly even though it is cwebp's default,
  so the §4 guarantee (no GPS, no camera serials on a public site) is
  visible at the call site rather than inherited from a default that could
  change under us.
  """
  @spec encode(String.t(), Path.t(), Path.t(), pos_integer(), pos_integer()) ::
          {:ok, %{width: pos_integer(), height: pos_integer(), bytes: pos_integer()}}
          | {:error, term()}
  def encode(cwebp, src, dest, max_edge, quality) do
    with {:ok, source_dims} <- dimensions(src),
         {target_w, target_h} = fit(source_dims, max_edge),
         :ok <- File.mkdir_p(Path.dirname(dest)),
         :ok <- run_cwebp(cwebp, src, dest, target_w, target_h, quality, source_dims),
         {:ok, {actual_w, actual_h}} <- dimensions(dest),
         {:ok, %File.Stat{size: size}} when size > 0 <- File.stat(dest) do
      {:ok, %{width: actual_w, height: actual_h, bytes: size}}
    else
      {:ok, %File.Stat{size: 0}} -> {:error, :empty_output}
      {:error, reason} -> {:error, reason}
    end
  end

  # `-resize` is omitted entirely when the source already fits, so cwebp
  # re-encodes at native size instead of resampling to the same numbers.
  defp run_cwebp(cwebp, src, dest, target_w, target_h, quality, source_dims) do
    resize_args =
      if {target_w, target_h} == source_dims do
        []
      else
        ["-resize", Integer.to_string(target_w), Integer.to_string(target_h)]
      end

    args =
      ["-quiet", "-mt", "-metadata", "none", "-q", Integer.to_string(quality)] ++
        resize_args ++ [src, "-o", dest]

    case System.cmd(cwebp, args, stderr_to_stdout: true) do
      {_out, 0} -> :ok
      {out, code} -> {:error, {:cwebp_failed, code, String.trim(out)}}
    end
  end

  defp read_head(path) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, io} ->
        result = :file.read(io, @head_bytes)
        :file.close(io)

        case result do
          {:ok, data} -> {:ok, data}
          :eof -> {:error, :empty_file}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # --- JPEG -----------------------------------------------------------------

  defp jpeg_dimensions(<<0xFF, marker, rest::binary>>) when marker in @sof_markers do
    case rest do
      <<_len::16, _precision::8, h::16, w::16, _::binary>> -> {:ok, {w, h}}
      _ -> {:error, :truncated_sof}
    end
  end

  defp jpeg_dimensions(<<0xFF, 0xDA, _::binary>>), do: {:error, :no_sof_before_scan}
  defp jpeg_dimensions(<<0xFF, 0xFF, rest::binary>>), do: jpeg_dimensions(<<0xFF, rest::binary>>)

  defp jpeg_dimensions(<<0xFF, marker, rest::binary>>) when marker in @standalone_markers,
    do: jpeg_dimensions(rest)

  defp jpeg_dimensions(<<0xFF, _marker, len::16, rest::binary>>) when len >= 2 do
    skip = len - 2

    case rest do
      <<_::binary-size(^skip), tail::binary>> -> jpeg_dimensions(tail)
      _ -> {:error, :truncated_segment}
    end
  end

  defp jpeg_dimensions(_), do: {:error, :no_sof_found}

  defp jpeg_orientation(<<0xFF, 0xE1, len::16, rest::binary>>) when len >= 8 do
    exif_size = len - 8

    case rest do
      <<"Exif", 0, 0, exif::binary-size(^exif_size), tail::binary>> ->
        exif_orientation(exif) || jpeg_orientation(tail)

      <<"Exif", 0, 0, exif::binary>> ->
        exif_orientation(exif) || 1

      _ ->
        skip_segment(rest, len - 2, &jpeg_orientation/1, 1)
    end
  end

  defp jpeg_orientation(<<0xFF, 0xDA, _::binary>>), do: 1

  defp jpeg_orientation(<<0xFF, 0xFF, rest::binary>>),
    do: jpeg_orientation(<<0xFF, rest::binary>>)

  defp jpeg_orientation(<<0xFF, marker, rest::binary>>) when marker in @standalone_markers,
    do: jpeg_orientation(rest)

  defp jpeg_orientation(<<0xFF, _marker, len::16, rest::binary>>) when len >= 2,
    do: skip_segment(rest, len - 2, &jpeg_orientation/1, 1)

  defp jpeg_orientation(_), do: 1

  defp skip_segment(bin, skip, continue, fallback) do
    case bin do
      <<_::binary-size(^skip), tail::binary>> -> continue.(tail)
      _ -> fallback
    end
  end

  # --- EXIF (TIFF container) ------------------------------------------------

  defp exif_orientation(<<"II", 42::little-16, ifd_offset::little-32, _::binary>> = tiff),
    do: ifd_orientation(tiff, ifd_offset, :little)

  defp exif_orientation(<<"MM", 42::big-16, ifd_offset::big-32, _::binary>> = tiff),
    do: ifd_orientation(tiff, ifd_offset, :big)

  defp exif_orientation(_), do: nil

  defp ifd_orientation(tiff, offset, endian) when offset >= 8 do
    case tiff do
      <<_::binary-size(^offset), count::binary-size(2), entries::binary>> ->
        find_orientation_entry(entries, decode_uint(count, endian), endian)

      _ ->
        nil
    end
  end

  defp ifd_orientation(_, _, _), do: nil

  defp find_orientation_entry(_entries, 0, _endian), do: nil

  defp find_orientation_entry(<<entry::binary-size(12), rest::binary>>, n, endian) when n > 0 do
    <<tag::binary-size(2), _type::binary-size(2), _count::binary-size(4), value::binary-size(4)>> =
      entry

    if decode_uint(tag, endian) == 0x0112 do
      # Orientation is a SHORT, so it occupies the first 2 bytes of the
      # 4-byte inline value field.
      case decode_uint(binary_part(value, 0, 2), endian) do
        v when v in 1..8 -> v
        _ -> nil
      end
    else
      find_orientation_entry(rest, n - 1, endian)
    end
  end

  defp find_orientation_entry(_, _, _), do: nil

  defp decode_uint(bin, :little), do: :binary.decode_unsigned(bin, :little)
  defp decode_uint(bin, :big), do: :binary.decode_unsigned(bin, :big)

  # --- WebP -----------------------------------------------------------------

  # Chunk layout: 4-byte FourCC, 4-byte little-endian size, payload padded to
  # an even length.
  defp webp_dimensions(
         <<"VP8X", _size::little-32, _flags::8, _rsv::binary-size(3), w_minus_1::little-24,
           h_minus_1::little-24, _::binary>>
       ),
       do: {:ok, {w_minus_1 + 1, h_minus_1 + 1}}

  defp webp_dimensions(
         <<"VP8 ", _size::little-32, _tag::binary-size(3), 0x9D, 0x01, 0x2A, w::little-16,
           h::little-16, _::binary>>
       ),
       # Top 2 bits of each 16-bit field are a scaling hint, not part of the size.
       do: {:ok, {w &&& 0x3FFF, h &&& 0x3FFF}}

  defp webp_dimensions(<<"VP8L", _size::little-32, 0x2F, bits::little-32, _::binary>>) do
    {:ok, {(bits &&& 0x3FFF) + 1, (bits >>> 14 &&& 0x3FFF) + 1}}
  end

  defp webp_dimensions(<<_fourcc::binary-size(4), size::little-32, rest::binary>>) do
    padded = size + rem(size, 2)

    case rest do
      <<_::binary-size(^padded), tail::binary>> -> webp_dimensions(tail)
      _ -> {:error, :truncated_webp}
    end
  end

  defp webp_dimensions(_), do: {:error, :no_webp_dimensions}
end
