defmodule Orchestrator.IngestTest do
  use Orchestrator.DataCase, async: false
  use Oban.Testing, repo: Orchestrator.Repo, engine: Oban.Engines.Lite

  import ExUnit.CaptureLog
  require Ecto.Query

  alias Orchestrator.{FakeAiWorker, ImportStatus, Ingest, Photos}
  alias Orchestrator.Photos.Photo

  alias Orchestrator.Workers.{
    AiCurationWorker,
    ConversionWorker,
    EmbeddingWorker,
    LocalBatchImportWorker
  }

  @moduletag :tmp_dir
  @description %{
    "subject" => "A cat on a wall",
    "content_type" => "street",
    "artistic_mood" => "calm",
    "lighting_critique" => "Soft.",
    "suggested_tags" => ["cat", "wall"]
  }

  setup %{tmp_dir: dir} do
    old = Application.get_env(:orchestrator, :uploads_dir)
    uploads = Path.join(dir, "uploads")
    File.mkdir_p!(uploads)
    Application.put_env(:orchestrator, :uploads_dir, uploads)
    on_exit(fn -> Application.put_env(:orchestrator, :uploads_dir, old) end)

    source = Path.join(dir, "DSC_1234.NEF")
    File.write!(source, "raw")
    jpeg = Path.join(Path.expand(uploads), "DSC_1234.jpg")
    File.write!(jpeg, "jpeg")
    Phoenix.PubSub.subscribe(Orchestrator.PubSub, "photo_updates")
    %{source: source, jpeg: jpeg}
  end

  defp add(jpeg, source, extra \\ %{}) do
    attrs = Map.merge(%{file_path: jpeg, source_path: source, source: "local"}, extra)
    {:ok, photo} = Ingest.add_photo(attrs, "ref")
    photo
  end

  defp run_description(photo, opts \\ []),
    do: perform_job(AiCurationWorker, %{"file_path" => photo.file_path, "ref" => "ref"}, opts)

  test "a photo is converted by path, or uploaded if Python can't see it",
       %{tmp_dir: dir} = ctx do
    original = %{"width" => 60, "height" => 40, "format" => "tiff", "bits" => 16, "bytes" => 9}
    body = %{"jpeg_path" => ctx.jpeg, "captured_at" => "2020-05-05T09:00:00"}
    ok = {200, Map.put(body, "original", original)}
    test = self()
    [seen, unseen] = for name <- ["été 1.TIF", "b.TIF"], do: Path.join(dir, name)
    for path <- [seen, unseen], do: File.write!(path, "tiff")

    FakeAiWorker.start(%{
      "/api/v1/convert" => fn
        %{"path" => ^seen} ->
          ok

        %{"path" => _} ->
          {404, %{"detail" => "File not found"}}

        %{"file" => file} ->
          send(test, {:upload, file.filename, File.read!(file.path)})
          ok
      end
    })

    assert :ok = perform_job(ConversionWorker, %{"file_path" => seen, "ref" => "ref"})
    refute_received {:upload, _, _}

    assert [%{captured_at: ~N[2020-05-05 09:00:00], original: kept}] =
             Orchestrator.Repo.all(Photo)

    assert %{width: 60, height: 40, format: "tiff", bits: 16, bytes: 9} = kept

    Orchestrator.Repo.delete_all(Photo)
    assert :ok = perform_job(ConversionWorker, %{"file_path" => unseen, "ref" => "ref"})
    assert_received {:upload, "b.TIF", "tiff"}
  end

  test "a converted photo can be seen, rated and scored before it is described", ctx do
    FakeAiWorker.start(%{
      "/api/v1/convert" =>
        {200, %{"jpeg_path" => ctx.jpeg, "technical_score" => 61, "captured_at" => "garbled"}},
      # Nor does a size that makes no sense.
      "/api/v1/exif" => {200, %{"original" => %{"width" => "?"}}}
    })

    assert :ok = perform_job(ConversionWorker, %{"file_path" => ctx.source})

    assert [%Photo{curation_status: "pending", technical_score: 61} = photo] =
             Photos.list_photos()

    assert_received {:photo_ready, _}
    assert [id] = Photos.cull_queue_ids()
    assert id == photo.id
    assert_enqueued(worker: EmbeddingWorker, args: %{photo_id: photo.id})
    assert_enqueued(worker: AiCurationWorker, args: %{file_path: photo.file_path})

    Photos.rate_photo(photo.id, 5)
    Photos.override_curation(photo.id, %{clip_embedding: List.duplicate(0.1, 768)})
    assert [{^id, _, 5}] = Photos.list_rated_with_embeddings()
  end

  test "converting the same original again doesn't import it twice", ctx do
    add(ctx.jpeg, ctx.source)
    assert :ok = perform_job(ConversionWorker, %{"file_path" => ctx.source})
    assert Photos.count_photos() == 1
  end

  test "a description keeps ratings and tags added while waiting for it", ctx do
    FakeAiWorker.start(%{"/api/v1/curate" => {200, @description}})
    photo = add(ctx.jpeg, ctx.source)
    Photos.rate_photo(photo.id, 4)
    Photos.add_tag(photo.id, "favourite")

    assert :ok = run_description(photo)

    assert %{
             curation_status: "complete",
             subject: "A cat on a wall",
             user_rating: 4,
             suggested_tags: ["cat", "wall", "favourite"]
           } = Photos.get_photo!(photo.id)
  end

  test "a failed description leaves the photo rated, visible and retryable", ctx do
    FakeAiWorker.start(%{"/api/v1/curate" => {500, %{"detail" => "model crashed"}}})
    photo = add(ctx.jpeg, ctx.source)
    Photos.rate_photo(photo.id, 5)

    capture_log(fn ->
      assert {:error, _} = run_description(photo, attempt: 1, max_attempts: 3)
      assert Photos.get_photo!(photo.id).curation_status == "pending"
      refute_received {:curation_failed, _, _, _}

      assert {:error, _} = run_description(photo, attempt: 3, max_attempts: 3)
      assert_received {:curation_failed, _, _, _}
    end)

    assert [%{user_rating: 5, curation_status: "failed", failure_reason: reason}] =
             Photos.list_photos()

    assert reason =~ "model crashed"
    assert [_] = Photos.list_photos(filter: :failed)
    # It's in the library, so importing the folder again must not duplicate it.
    assert MapSet.member?(Photos.existing_stems(["DSC_1234"]), "DSC_1234")

    assert {:ok, _} = Ingest.retry(photo.id)

    assert %{curation_status: "pending", user_rating: 5, failure_reason: nil} =
             Photos.get_photo!(photo.id)

    assert {:error, :not_found} = Ingest.retry(photo.id)
  end

  test "photos wait for a stopped service instead of failing", ctx do
    photo = add(ctx.jpeg, ctx.source)
    other = Path.join(ctx.tmp_dir, "b.TIF")
    File.write!(other, "tiff")

    capture_log(fn ->
      FakeAiWorker.start(%{"/api/v1/curate" => {503, %{"detail" => "loading"}}})
      assert {:snooze, _} = run_description(photo, attempt: 3, max_attempts: 3)

      # Now nothing is listening at all. The fake server's cleanup resets this.
      {:ok, socket} = :gen_tcp.listen(0, ip: :loopback)
      {:ok, port} = :inet.port(socket)
      :gen_tcp.close(socket)
      Application.put_env(:orchestrator, :ai_worker_url, "http://127.0.0.1:#{port}")

      assert {:snooze, _} = run_description(photo, attempt: 3, max_attempts: 3)
      assert {:snooze, _} = perform_job(EmbeddingWorker, %{"photo_id" => photo.id})
      assert {:snooze, _} = perform_job(ConversionWorker, %{"file_path" => other})
    end)

    refute_received {:curation_failed, _, _, _}
    refute_received {:conversion_failed, _, _, _}
    assert Photos.get_photo!(photo.id).curation_status == "pending"

    refute ImportStatus.snapshot().waiting
    job = Orchestrator.Repo.one!(Ecto.Query.where(Oban.Job, queue: "ai_jobs"))
    Orchestrator.Repo.update!(Ecto.Changeset.change(job, state: "scheduled", attempt: 1))
    assert ImportStatus.snapshot().waiting
  end

  test "rejecting a photo skips its description, and restoring it offers a retry", ctx do
    photo = add(ctx.jpeg, ctx.source)
    Photos.reject_photo(photo.id)
    # No fake server: this would fail if it asked for a description.
    assert :ok = run_description(photo)
    assert Photos.get_photo!(photo.id).curation_status == "rejected"

    assert {:ok, %{curation_status: "failed"}} = Photos.restore_photo(photo.id)
  end

  test "a photo rejected in bulk or during its description stays rejected", ctx do
    photo = add(ctx.jpeg, ctx.source)
    Photos.bulk_reject([photo.id])
    Photos.describe_photo(photo.id, @description)
    assert %{curation_status: "rejected", subject: "A cat" <> _} = Photos.get_photo!(photo.id)
    assert {:ok, %{curation_status: "complete"}} = Photos.restore_photo(photo.id)
  end

  test "a photo that can't be converted reports it once, on the last try", ctx do
    FakeAiWorker.start(%{"/api/v1/convert" => {500, %{"detail" => "corrupt"}}})
    args = %{"file_path" => ctx.source}

    capture_log(fn ->
      assert {:error, _} = perform_job(ConversionWorker, args, attempt: 1, max_attempts: 3)
      refute_received {:conversion_failed, _, _, _}
      assert {:error, _} = perform_job(ConversionWorker, args, attempt: 3, max_attempts: 3)
      assert_received {:conversion_failed, _, "DSC_1234.NEF", _}
    end)
  end

  test "a sample is picked from photos not in the library yet", ctx do
    add(ctx.jpeg, ctx.source)
    dir = Path.join(ctx.tmp_dir, "folder")
    File.mkdir_p!(dir)
    names = ["DSC_1234.jpg", "DSC_1234 copy.jpg", "DSC_2001.nef", "DSC_2001.jpg", "DSC_2002.jpg"]
    for name <- names, do: File.write!(Path.join(dir, name), "photo")
    File.write!(Path.join(dir, "cut_short.TIF"), "")

    assert :ok = perform_job(LocalBatchImportWorker, %{"dir_path" => dir, "sample" => 2})
    assert_received {:import_started, 2, 0}

    picked =
      for job <- all_enqueued(worker: ConversionWorker),
          do: Photos.normalize_stem(job.args["file_path"])

    assert Enum.sort(picked) == ["DSC_2001", "DSC_2002"]

    # With both a RAW and a JPEG, the JPEG is used.
    refute Enum.any?(all_enqueued(worker: ConversionWorker), &(&1.args["file_path"] =~ ".nef"))

    assert :ok = perform_job(LocalBatchImportWorker, %{"dir_path" => dir, "sample" => 1})
    assert_received {:import_started, 1, 1}
  end

  test "a missing folder is reported and not retried" do
    capture_log(fn ->
      assert {:cancel, _} = perform_job(LocalBatchImportWorker, %{"dir_path" => "/nope"})
    end)
  end

  test "status reports remaining work, running jobs and timings; interrupted jobs resume", ctx do
    refute ImportStatus.active?(ImportStatus.snapshot())
    add(ctx.jpeg, ctx.source)
    now = DateTime.utc_now()

    from(j in Oban.Job, where: j.worker == ^inspect(AiCurationWorker))
    |> Repo.update_all(
      set: [state: "executing", attempt: 2, attempted_at: DateTime.add(now, -90)]
    )

    Repo.insert!(%Oban.Job{
      worker: inspect(AiCurationWorker),
      queue: "ai_jobs",
      args: %{},
      state: "completed",
      attempted_at: DateTime.add(now, -30),
      completed_at: DateTime.add(now, -10)
    })

    status = ImportStatus.snapshot(now)
    assert ImportStatus.active?(status)
    assert status.left == %{scan: 0, convert: 0, embed: 1, describe: 1}
    assert [%{step: :describe, file: "DSC_1234.jpg", seconds: 90, attempt: 2}] = status.running
    assert status.average_ms.describe == 20_000

    assert ImportStatus.rescue_interrupted() == 1
    assert [%{state: "available", attempt: 1}] = all_enqueued(worker: AiCurationWorker)
  end
end
