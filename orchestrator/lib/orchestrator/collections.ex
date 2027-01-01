defmodule Orchestrator.Collections do
  @moduledoc """
  Named sets of photos, picked from one project or several.

  A project says where a photo belongs, and a photo has one. A collection is a
  selection made for some reason, and a photo can be in many: "Orange flowers"
  to print, "Early work" for a portfolio, a few to edit.

  What a collection is for is its type: see `Orchestrator.Collections.Type`.
  """

  import Ecto.Query

  alias Orchestrator.Collections.{Collection, Export, Item, Print, Type}
  alias Orchestrator.Photos.Photo
  alias Orchestrator.{Facet, Jpeg, Photos, Repo}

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
          order_by: [m.position, m.id],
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

  def update(collection, attrs), do: collection |> Collection.changeset(attrs) |> save()

  # Another window may have deleted it, which is an error and not a crash.
  defp save(changeset),
    do: Repo.update(changeset, stale_error_field: :id, stale_error_message: "It was deleted.")

  @doc "Delete the collection. Its photos stay."
  def delete(collection), do: Repo.delete(collection, allow_stale: true)

  @doc "The collection with this name, whatever its capitals, made if there isn't one."
  def find_or_create(name) do
    name = String.trim(name)

    case Repo.one(from c in Collection, where: fragment("lower(?) = lower(?)", c.name, ^name)) do
      nil -> create(%{name: name})
      collection -> {:ok, collection}
    end
  end

  @doc """
  Add photos in the order given. Returns how many weren't there yet. Leaves out
  photos that were deleted in the meantime.
  """
  def add(%Collection{id: id}, photo_ids) do
    there = MapSet.new(Repo.all(from p in Photo, where: p.id in ^photo_ids, select: p.id))
    last = Repo.one(from m in Item, where: m.collection_id == ^id, select: max(m.position)) || 0

    rows =
      for {photo_id, n} <- Enum.with_index(photo_ids, 1),
          photo_id in there,
          do: %{collection_id: id, photo_id: photo_id, position: last + n}

    {added, _} = Repo.insert_all(Item, rows, on_conflict: :nothing)
    added
  end

  @doc "Take photos out. They stay in their projects and the library."
  def remove(%Collection{id: id}, photo_ids) do
    query = from m in Item, where: m.collection_id == ^id and m.photo_id in ^photo_ids
    {removed, _} = Repo.delete_all(query)
    removed
  end

  @doc "Its photos that aren't rejected, in order, as `Item`s with `:photo` loaded."
  def items(%Collection{id: id}) do
    # Not the embedding, which is large and only used for scoring.
    fields = ~w(id url file_path source_path subject project user_rating original)a

    Repo.all(
      from [p, m] in visible(),
        where: m.collection_id == ^id,
        order_by: [m.position, m.id],
        select: {m, struct(p, ^fields)}
    )
    |> Enum.map(fn {item, photo} -> %{item | photo: photo} end)
  end

  def update_item(%Item{} = item, attrs), do: item |> Item.changeset(attrs) |> save()

  @doc "Move a photo one place earlier (`-1`) or later (`1`) in `items/1`."
  def move(%Collection{} = collection, item_id, step) when step in [-1, 1] do
    ids = collection |> items() |> Enum.map(& &1.id)

    with from when is_integer(from) <- Enum.find_index(ids, &(&1 == item_id)),
         true <- (from + step) in 0..(length(ids) - 1) do
      order = ids |> List.delete_at(from) |> List.insert_at(from + step, item_id)

      Repo.transaction(fn ->
        for {id, n} <- Enum.with_index(order, 1) do
          Repo.update_all(from(m in Item, where: m.id == ^id and m.position != ^n),
            set: [position: n]
          )
        end
      end)
    end

    :ok
  end

  @doc "How a photo is printed, or the collection as a whole."
  def print(%Collection{} = collection, item \\ nil),
    do: Facet.cascade(Print, [type(collection, :print), collection.print, item && item.print])

  @doc "What exporting the collection gives you."
  def export(%Collection{} = collection),
    do: Facet.cascade(Export, [type(collection, :export), collection.export])

  defp type(collection, facet), do: Type.get(collection.type).facets[facet]

  @doc "Decide print settings for the whole collection, or one photo if given its item."
  def set_print(collection, item, attrs),
    do: set_facet(item || collection, :print, Print, print(collection, item), attrs)

  def set_export(collection, attrs),
    do: set_facet(collection, :export, Export, export(collection), attrs)

  defp set_facet(owner, field, facet, in_force, attrs) do
    attrs = Facet.changed(in_force, attrs)

    with {:ok, level} <- Facet.change(facet, Map.fetch!(owner, field), attrs),
         do: owner |> Ecto.Changeset.change([{field, level}]) |> save()
  end

  @doc "Print a photo like the rest of its collection again."
  def clear_print(%Item{} = item), do: item |> Ecto.Changeset.change(print: nil) |> save()

  @doc "Which of these photos are in the collection."
  def among(%Collection{id: id}, photo_ids) do
    from(m in Item,
      where: m.collection_id == ^id and m.photo_id in ^photo_ids,
      select: m.photo_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  @doc "The names of the collections a photo is in."
  def names(photo_id) do
    Repo.all(
      from c in Collection,
        join: m in Item,
        on: m.collection_id == c.id,
        where: m.photo_id == ^photo_id,
        order_by: fragment("lower(?)", c.name),
        select: c.name
    )
  end

  @doc "How many of these photos each collection has, by collection id."
  def counts(photo_ids) do
    from(m in Item,
      where: m.photo_id in ^photo_ids,
      group_by: m.collection_id,
      select: {m.collection_id, count(m.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "Whether the photo is wider than it's tall."
  def landscape?(%Item{photo: photo}) do
    case Jpeg.size(photo.file_path) do
      {width, height} -> width > height
      nil -> false
    end
  end

  defp visible do
    from p in Photo,
      join: m in Item,
      on: m.photo_id == p.id,
      where: p.curation_status in ^Photos.usable_statuses()
  end
end
