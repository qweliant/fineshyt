defmodule Orchestrator.Workers.ConversionWorker do
  @moduledoc """
  Oban worker that hands a single source file (RAW or otherwise) to the
  Python AI service for conversion to a resized JPEG, then adds the result to
  the library.

  ## Queue and concurrency

  Runs on the `:conversion` queue, which allows parallel execution since
  RAW conversion is purely CPU-bound and stateless. Curation is the
  bottleneck and is intentionally serialized in `AiCurationWorker`.

  ## Flow

    1. Send the photo's path to `http://127.0.0.1:8000/api/v1/convert` with a
       60s timeout (rawpy on a large RAW file can take that long). Under
       Docker the worker may not see the drive the photo is on; it answers
       404 and gets the bytes uploaded instead. For a RAW whose JPEG preview
       `Orchestrator.RawPreview` can get, only that preview is uploaded.
    2. On HTTP 200, hand the JPEG to `Orchestrator.Ingest.add_photo/2`,
       which puts it in the gallery and queues its embedding and description.
    3. If the service isn't running, wait for it without using up a try.
    4. On any other non-200, transport error, or exception: detail is logged,
       recorded to `Orchestrator.ErrorLog`, and `{:error, reason}` is
       returned so Oban will retry up to `max_attempts: 3`. The last failure
       is broadcast as `{:conversion_failed, ref, basename, reason}`.
  """

  use Oban.Worker,
    queue: :conversion,
    max_attempts: 3

  require Logger

  alias Orchestrator.{AiWorker, ErrorLog, Ingest, Photos, RawPreview}
  alias Orchestrator.Photos.Original

  @worker_name "ConversionWorker"

  @doc """
  Oban entry point. Convert a single source file to JPEG and enqueue
  curation.

  See the module doc for the full flow.

  ## Parameters

    * `job` — `%Oban.Job{}`. `job.args` must include `"file_path"`.
      Optional keys: `"ref"`, `"source"`, `"project"`.

  ## Returns

    * `:ok` — conversion succeeded and the curation job has been enqueued.
    * `{:error, reason}` — surfaced to Oban for retry handling.
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"file_path" => file_path} = args} = job) do
    ref = Map.get(args, "ref", inspect(make_ref()))
    source = Map.get(args, "source", "local")
    project = Map.get(args, "project")

    # A rerun after an interrupted attempt must not import the photo twice.
    result =
      if Photos.imported_from?(file_path),
        do: :ok,
        else: convert(job, file_path, ref, source, project)

    with {:error, reason} <- result do
      if job.attempt >= job.max_attempts,
        do: Photos.broadcast({:conversion_failed, ref, Path.basename(file_path), reason})

      result
    end
  end

  defp convert(job, file_path, ref, source, project) do
    Logger.info("Converting #{Path.basename(file_path)}...")

    {response, captured_at} = request_conversion(file_path)

    if AiWorker.down?(response),
      do: AiWorker.wait("a photo to convert"),
      else: finish(response, captured_at, job, file_path, ref, source, project)
  end

  defp finish(response, captured_at, job, file_path, ref, source, project) do
    case response do
      {:read_error, posix} ->
        Logger.error("Could not read source file #{Path.basename(file_path)}: #{inspect(posix)}")

        record_error(job, Path.basename(file_path), "Read failed: #{inspect(posix)}",
          detail: %{file_path: file_path, posix: inspect(posix)}
        )

        {:error, "read failed: #{inspect(posix)}"}

      {:ok, %Req.Response{status: 200, body: %{"jpeg_path" => jpeg_path} = body}} ->
        Logger.info("Converted #{Path.basename(file_path)} → #{Path.basename(jpeg_path)}")

        # `jpeg_path` is the ai_worker's *own* view of the file, which under
        # Docker is a container path. Both sides share one uploads dir, so
        # resolve it against ours by basename.
        local_jpeg_path = Orchestrator.Uploads.path(Path.basename(jpeg_path))

        attrs = %{
          file_path: local_jpeg_path,
          # The original, which is where any XMP sidecar lives.
          source_path: file_path,
          source: source,
          project: project,
          technical_score: body["technical_score"],
          sharpness_score: body["sharpness_score"],
          exposure_score: body["exposure_score"],
          captured_at: captured_at || body["captured_at"],
          original: original(file_path, body["original"])
        }

        case Ingest.add_photo(attrs, ref) do
          {:ok, _photo} ->
            :ok

          {:error, reason} ->
            record_error(job, Path.basename(file_path), "Save failed: #{inspect(reason)}", [])
            {:error, "save failed: #{inspect(reason)}"}
        end

      {:ok, %Req.Response{status: status, body: body}} ->
        detail = get_in(body, ["detail"]) || "status #{status}"
        Logger.error("Conversion failed for #{Path.basename(file_path)}: #{inspect(detail)}")

        record_error(job, Path.basename(file_path), "API #{status}: #{inspect(detail)}",
          status: status,
          detail: body
        )

        {:error, inspect(detail)}

      {:error, reason} ->
        Logger.error("Could not reach convert API: #{inspect(reason)}")

        record_error(job, Path.basename(file_path), "Transport: #{inspect(reason)}",
          detail: %{transport: inspect(reason)}
        )

        {:error, inspect(reason)}
    end
  end

  # For a RAW only its preview was converted, so ask about the file itself. If
  # Python can't see it, its preview usually has the same size.
  defp original(file_path, converted) do
    if RawPreview.raw?(file_path),
      do:
        Original.read(file_path) ||
          Original.new(
            converted &&
              Map.merge(converted, %{
                "format" => "raw",
                "bits" => nil,
                "profile" => nil,
                "bytes" => nil
              })
          ),
      else: Original.new(converted)
  end

  # Returns the response and, for a RAW preview, the date from the RAW.
  defp request_conversion(file_path) do
    name = Path.basename(file_path)

    case RawPreview.fetch(file_path) do
      {:ok, preview} ->
        file = file_part(preview.jpeg, Path.rootname(name) <> ".jpg")
        {post(file: file, rotate: "#{preview.rotate}"), preview.captured_at}

      :none ->
        {post_file(file_path, name), nil}
    end
  end

  defp post_file(file_path, name) do
    with {:ok, %Req.Response{status: 404}} <- post(path: file_path) do
      case File.read(file_path) do
        {:ok, data} -> post(file: file_part(data, name))
        {:error, posix} -> {:read_error, posix}
      end
    end
  end

  # The filename's extension picks the worker's RAW or PIL decode path.
  defp file_part(data, name),
    do: {data, filename: name, content_type: "application/octet-stream"}

  defp post(form) do
    Req.post(AiWorker.url("/api/v1/convert"),
      form_multipart: form,
      # rawpy on a large RAW file can take up to 60s
      receive_timeout: 60_000
    )
  end

  defp record_error(%Oban.Job{attempt: attempt, max_attempts: max}, basename, reason, opts) do
    ErrorLog.record(%{
      worker: @worker_name,
      file: basename,
      reason: reason,
      status: Keyword.get(opts, :status),
      detail: Keyword.get(opts, :detail),
      attempt: attempt,
      max: max
    })
  end
end
