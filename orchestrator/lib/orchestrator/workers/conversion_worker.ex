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

    1. Read the source bytes locally (for a RAW, the JPEG preview inside it if
       `Orchestrator.RawPreview` can get one) and upload them (multipart) to
       `http://127.0.0.1:8000/api/v1/convert` with a 60s timeout (rawpy on a
       large RAW file can take that long). Uploading bytes rather than a path
       means the worker container never needs filesystem access to the
       source — which matters when photos live on a drive Docker can't mount.
    2. On HTTP 200, hand the JPEG to `Orchestrator.Ingest.add_photo/2`,
       which puts it in the gallery and queues its embedding and description.
    3. On any non-200, transport error, or exception: detail is logged,
       recorded to `Orchestrator.ErrorLog`, and `{:error, reason}` is
       returned so Oban will retry up to `max_attempts: 3`. The last failure
       is broadcast as `{:conversion_failed, ref, basename, reason}`.
  """

  use Oban.Worker,
    queue: :conversion,
    max_attempts: 3

  require Logger

  alias Orchestrator.{ErrorLog, Ingest, Photos, RawPreview}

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

    # Read the source bytes here (the native orchestrator can read any path
    # the host can, including external drives Docker Desktop can't bind-mount)
    # and upload them, rather than handing the worker a path it can't resolve.
    case read_image(file_path) do
      {:ok, upload} ->
        upload_and_convert(job, upload, file_path, ref, source, project)

      {:error, posix} ->
        Logger.error("Could not read source file #{Path.basename(file_path)}: #{inspect(posix)}")

        record_error(job, Path.basename(file_path), "Read failed: #{inspect(posix)}",
          detail: %{file_path: file_path, posix: inspect(posix)}
        )

        {:error, "read failed: #{inspect(posix)}"}
    end
  end

  # The filename's extension picks the worker's RAW or PIL decode path.
  defp read_image(file_path) do
    name = Path.basename(file_path)

    case RawPreview.fetch(file_path) do
      {:ok, preview} ->
        {:ok,
         %{
           form: [
             file: file_part(preview.jpeg, Path.rootname(name) <> ".jpg"),
             rotate: "#{preview.rotate}"
           ],
           captured_at: preview.captured_at
         }}

      :none ->
        with {:ok, data} <- File.read(file_path),
             do: {:ok, %{form: [file: file_part(data, name)], captured_at: nil}}
    end
  end

  defp file_part(data, name),
    do: {data, filename: name, content_type: "application/octet-stream"}

  defp upload_and_convert(job, upload, file_path, ref, source, project) do
    case Req.post(Orchestrator.AiWorker.url("/api/v1/convert"),
           form_multipart: upload.form,
           # rawpy on a large RAW file can take up to 60s
           receive_timeout: 60_000
         ) do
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
          captured_at: upload.captured_at || body["captured_at"]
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
