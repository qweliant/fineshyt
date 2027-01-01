defmodule Orchestrator.Collections do
  @moduledoc """
  Named sets of photos, picked from one project or several.

  A project says where a photo belongs, and a photo has one. A collection is a
  selection made for some reason, and a photo can be in many: "Orange flowers"
  to print, "Early work" for a portfolio, a few to edit.

  There are deliberately no kinds of collection. Exporting, printing or
  publishing are things to do with any of them, so each is built once, and a
  collection's reason can change or be one we never thought of.
  """

  import Ecto.Query

  alias Orchestrator.Collections.Collection
  alias Orchestrator.Photos.Photo
  alias Orchestrator.{Photos, Repo}

  @members "collection_photos"

  @doc "All collections by name, without counts."
  def list, do: Repo.all(from c in Collection, order_by: fragment("lower(?)", c.name))

  @doc """
  All collections as `%{collection:, count:, cover_url:, projects:}`, or only
  those with photos from `project`.
  """
  def list_with_covers(project \\ nil) do
    members =
      Repo.all(
        from [p, m] in visible(),
          order_by: m.id,
          select: {m.collection_id, p.url, p.project}
      )
      |> Enum.group_by(&elem(&1, 0))

    for collection <- list(),
        photos = Map.get(members, collection.id, []),
        projects = projects(photos),
        project == nil or project in projects do
      %{
        collection: collection,
        count: length(photos),
        cover_url: Enum.find_value(photos, &elem(&1, 1)),
        projects: projects
      }
    end
  end

  defp projects(photos) do
    photos |> Enum.map(&elem(&1, 2)) |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq()
  end

  def get(id), do: Repo.get(Collection, id)

  def create(attrs), do: %Collection{} |> Collection.changeset(attrs) |> Repo.insert()

  def update(collection, attrs), do: collection |> Collection.changeset(attrs) |> Repo.update()

  @doc "Delete the collection. Its photos stay."
  def delete(collection), do: Repo.delete(collection)

  @doc "The collection with this name, whatever its capitals, made if there isn't one."
  def find_or_create(name) do
    name = String.trim(name)

    case Repo.one(from c in Collection, where: fragment("lower(?) = lower(?)", c.name, ^name)) do
      nil -> create(%{name: name})
      collection -> {:ok, collection}
    end
  end

  @doc "Add photos in the order given. Returns how many weren't there yet."
  def add(%Collection{id: id}, photo_ids) do
    rows = for photo_id <- photo_ids, do: %{collection_id: id, photo_id: photo_id}
    {added, _} = Repo.insert_all(@members, rows, on_conflict: :nothing)
    added
  end

  @doc "Take photos out. They stay in their projects and the library."
  def remove(%Collection{id: id}, photo_ids) do
    query = from m in @members, where: m.collection_id == ^id and m.photo_id in ^photo_ids
    {removed, _} = Repo.delete_all(query)
    removed
  end

  @doc "The photos, in the order they were added, without the rejected ones."
  def photos(%Collection{id: id}) do
    Repo.all(
      from [p, m] in visible(),
        where: m.collection_id == ^id,
        order_by: m.id,
        # Not the embedding, which is large and only used for scoring.
        select: struct(p, [:id, :url, :subject, :project, :user_rating])
    )
  end

  defp visible do
    from p in Photo,
      join: m in @members,
      on: m.photo_id == p.id,
      where: p.curation_status in ^Photos.usable_statuses()
  end
end
