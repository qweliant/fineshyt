defmodule Orchestrator.Ingest do
  @moduledoc """
  Puts a converted photo in the library and queues the slow work behind it.

  A photo is usable (visible, rateable, scoreable) as soon as its JPEG exists.
  The CLIP embedding and the vision model's description arrive later, on
  separate queues, and neither can take the photo away again if it fails.
  """

  require Logger

  alias Orchestrator.{Photos, Repo, Sidecars}
  alias Orchestrator.Workers.{AiCurationWorker, EmbeddingWorker}

  @doc """
  Add a converted photo and queue its embedding and description.

  The row and both jobs are committed together, so a row always has work
  queued for it and a rerun can treat "row exists" as "already handled".
  Seeds the rating and keywords from an XMP sidecar next to `:source_path`.
  """
  def add_photo(attrs, ref) do
    result =
      Repo.transaction(fn ->
        photo = insert_photo!(attrs)
        Oban.insert!(description_job(photo, ref))
        photo
      end)

    with {:ok, photo} <- result do
      Photos.broadcast({:photo_ready, photo.id})
      {:ok, photo}
    end
  end

  @doc """
  The row for `attrs.file_path`, created if it doesn't exist yet. Covers
  description jobs queued by versions that only wrote the row at the end.
  """
  def ensure_photo(attrs) do
    case Photos.get_by_file_path(attrs.file_path) do
      nil -> Repo.transaction(fn -> insert_photo!(attrs) end)
      photo -> {:ok, photo}
    end
  end

  @doc "Queue another try at describing a photo whose description failed."
  def retry(photo_id) do
    with {:ok, photo} <- Photos.retry_failed(photo_id) do
      if is_nil(photo.clip_embedding), do: Oban.insert(EmbeddingWorker.new(%{photo_id: photo.id}))
      Oban.insert(description_job(photo, inspect(make_ref())))
      {:ok, photo}
    end
  end

  defp insert_photo!(attrs) do
    sidecar = read_sidecar(attrs[:source_path])

    attrs =
      Map.merge(attrs, %{
        url: "/uploads/#{Path.basename(attrs.file_path)}",
        curation_status: "pending",
        user_rating: sidecar[:rating],
        suggested_tags: sidecar[:keywords] || [],
        captured_at: parse_time(attrs[:captured_at])
      })

    case Photos.create_photo(attrs) do
      {:ok, photo} ->
        Oban.insert!(EmbeddingWorker.new(%{photo_id: photo.id}))
        photo

      {:error, changeset} ->
        Repo.rollback(changeset)
    end
  end

  defp description_job(photo, ref) do
    AiCurationWorker.new(%{
      "file_path" => photo.file_path,
      "source_path" => photo.source_path,
      "ref" => ref,
      "source" => photo.source,
      "project" => photo.project
    })
  end

  # A camera with a garbled clock shouldn't cost the user the photo.
  defp parse_time(text) when is_binary(text) do
    case NaiveDateTime.from_iso8601(text) do
      {:ok, time} -> time
      _ -> nil
    end
  end

  defp parse_time(_), do: nil

  defp read_sidecar(nil), do: %{}

  defp read_sidecar(source_path) do
    case Sidecars.read(source_path) do
      {:ok, meta} ->
        meta

      :none ->
        %{}

      {:error, reason} ->
        Logger.warning("XMP sidecar read failed for #{source_path}: #{inspect(reason)}")
        %{}
    end
  end
end
