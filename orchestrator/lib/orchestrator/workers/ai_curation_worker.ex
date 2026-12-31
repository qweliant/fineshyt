defmodule Orchestrator.Workers.AiCurationWorker do
  @moduledoc """
  Oban worker that asks the vision model to describe a photo that is already
  in the library, and saves the subject, mood, lighting note and tags.

  ## Queue and concurrency

  Runs on the `:ai_jobs` queue with `max_attempts: 3`. The queue is
  configured with concurrency 1 in `config.exs` so only one image is in
  flight at a time — the local Ollama instance has limited RAM and parallel
  curation requests would thrash. The companion `ConversionWorker` runs in
  parallel since RAW conversion is purely CPU.

  ## Flow

    1. Find the photo's row, creating it for jobs queued by older versions.
    2. Skip photos that are already described, or rejected in the meantime.
    3. POST the image to `/api/v1/curate` with a 5-minute receive timeout.
    4. On success, save the description and broadcast
       `{:curation_complete, ref, metadata, basename}` on `"photo_updates"`.
    5. If the service or the model isn't running, wait for it without using
       up a try.
    6. On any other failure, record it in `Orchestrator.ErrorLog` and let Oban retry.
       After the last attempt the photo is marked `"failed"` and
       `{:curation_failed, ref, basename, reason}` is broadcast. It keeps its
       rating and stays in the gallery, where it can be retried.

  ## Job args

    * `"file_path"` (required) — absolute path to the converted JPEG
    * `"ref"` (required) — opaque reference echoed back in PubSub messages
    * `"source"` (optional, default `"upload"`)
    * `"project"` (optional)

  ## Return values (visible to Oban)

    * `:ok` — success or skipped
    * `{:snooze, seconds}` — the service isn't running; look again soon
    * `{:error, reason}` — surfaced to Oban so it can retry
  """

  use Oban.Worker,
    queue: :ai_jobs,
    max_attempts: 3

  require Logger

  alias Orchestrator.{AiWorker, ErrorLog, Ingest, Photos}

  @worker_name "AiCurationWorker"

  @doc """
  Oban entry point. Curate a single image and persist its metadata.

  See the module doc for full flow. This function is the only public API
  on the worker — Oban dispatches all jobs through it.

  ## Parameters

    * `job` — `%Oban.Job{}`. `job.args` must include `"file_path"` and
      `"ref"`; see module doc for the optional fields.

  ## Returns

    * `:ok` — curation succeeded *or* the file was already processed.
    * `{:error, reason}` — surfaced to Oban for retry handling. After the
      final attempt the worker also marks the photo failed and emits
      `{:curation_failed, ref, basename, reason}` on the `"photo_updates"`
      PubSub topic.
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"file_path" => file_path, "ref" => ref} = args} = job) do
    basename = Path.basename(file_path)

    with {:ok, photo} <- load_photo(file_path, args) do
      if photo.curation_status in ["complete", "rejected"] do
        Logger.info("Skipping #{basename} — already #{photo.curation_status}.")
        Photos.broadcast({:curation_skipped, ref, basename})
        :ok
      else
        curate(photo, ref, basename, job)
      end
    else
      {:error, reason} ->
        record_error(job, basename, "Could not load photo: #{inspect(reason)}", [])
        {:error, inspect(reason)}
    end
  end

  # Jobs queued by older versions have no row yet, and may point outside the
  # uploads dir.
  defp load_photo(file_path, args) do
    dest = Orchestrator.Uploads.path(Path.basename(file_path))
    File.mkdir_p!(Path.dirname(dest))
    if file_path != dest and not File.exists?(dest), do: File.cp!(file_path, dest)

    Ingest.ensure_photo(%{
      file_path: dest,
      source: Map.get(args, "source", "local"),
      source_path: Map.get(args, "source_path"),
      project: Map.get(args, "project"),
      technical_score: Map.get(args, "technical_score"),
      sharpness_score: Map.get(args, "sharpness_score"),
      exposure_score: Map.get(args, "exposure_score"),
      captured_at: Map.get(args, "captured_at")
    })
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp curate(photo, ref, basename, job) do
    Logger.info("Describing #{basename}...")

    result =
      try do
        request_description(photo, ref, basename, job)
      rescue
        e ->
          msg = Exception.message(e)
          Logger.error("AI curation raised an exception: #{msg}")

          record_error(job, basename, "Exception: #{msg}",
            detail: %{
              exception: inspect(e),
              stacktrace: Exception.format_stacktrace(__STACKTRACE__)
            }
          )

          {:error, msg}
      end

    with {:error, reason} <- result do
      if job.attempt >= job.max_attempts, do: give_up(photo, ref, basename, reason)
      result
    end
  end

  defp request_description(photo, ref, basename, job) do
    form_fields = [
      file: {File.read!(photo.file_path), filename: basename, content_type: "image/jpeg"}
    ]

    response =
      Req.post(AiWorker.url("/api/v1/curate"),
        form_multipart: form_fields,
        receive_timeout: 300_000
      )

    if AiWorker.down?(response),
      do: AiWorker.wait("a photo to describe"),
      else: save_description(response, photo, ref, basename, job)
  end

  defp save_description(response, photo, ref, basename, job) do
    case response do
      {:ok, %Req.Response{status: 200, body: metadata}} ->
        {:ok, described} = Photos.describe_photo(photo.id, metadata)

        # No-op unless FINESHYT_SIDECAR_MODE=read-write. Failure is non-fatal.
        write_sidecar_back(described.source_path, described)

        Logger.info("Described #{basename}")
        Photos.broadcast({:curation_complete, ref, metadata, basename})
        :ok

      {:ok, %Req.Response{status: status, body: body}} ->
        detail = format_api_error(body)
        Logger.error("Python API failed for #{basename} with status #{status}: #{detail}")
        record_error(job, basename, "API #{status}: #{detail}", status: status, detail: body)
        {:error, "API #{status}: #{detail}"}

      {:error, reason} ->
        Logger.error("Failed to reach AI service for #{basename}: #{inspect(reason)}")

        record_error(job, basename, "Transport: #{inspect(reason)}",
          detail: %{transport: inspect(reason)}
        )

        {:error, inspect(reason)}
    end
  end

  defp give_up(photo, ref, basename, reason) do
    Logger.info("All attempts exhausted for #{basename}; it stays in the library undescribed.")
    Photos.mark_undescribed(photo.id, reason)
    Photos.broadcast({:curation_failed, ref, basename, reason})
  end

  # Pulls the most useful piece out of the structured `detail` payload that
  # ai_worker/src/main.py now returns. Falls back to inspect/2 for anything
  # unexpected so we never lose information.
  defp format_api_error(%{"detail" => detail}), do: format_api_error(detail)

  defp format_api_error(%{"error_type" => type, "message" => msg} = payload) do
    upstream =
      case payload do
        %{"upstream" => %{"status_code" => sc, "message" => um}} when not is_nil(sc) ->
          " (upstream #{sc}: #{um})"

        %{"upstream" => %{"message" => um}} when is_binary(um) ->
          " (upstream: #{um})"

        _ ->
          ""
      end

    "#{type}: #{msg}#{upstream}"
  end

  defp format_api_error(detail) when is_binary(detail), do: detail
  defp format_api_error(other), do: inspect(other)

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

  # ---- XMP sidecar helpers --------------------------------------------

  # No source path → can't write a sidecar (single-upload, no original on
  # disk to sit beside).
  defp write_sidecar_back(nil, _photo), do: :ok

  defp write_sidecar_back(source_path, photo) do
    case Orchestrator.Sidecars.write(source_path, photo) do
      {:ok, synced_at} ->
        # Persist the timestamp so the next write knows when we last
        # touched the sidecar (for skip-if-newer conflict policy).
        photo
        |> Ecto.Changeset.change(%{sidecar_synced_at: synced_at})
        |> Orchestrator.Repo.update()

      :skipped ->
        :ok

      {:error, reason} ->
        Logger.warning("XMP sidecar write failed for #{source_path}: #{inspect(reason)}")
        :ok
    end
  end
end
