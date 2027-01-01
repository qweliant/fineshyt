defmodule Orchestrator.Collections.Item do
  @moduledoc "A photo's place in a collection, and what the collection's tools know about it."

  use Ecto.Schema
  import Ecto.Changeset

  alias Orchestrator.Collections.{Collection, Print}

  schema "collection_photos" do
    belongs_to :collection, Collection
    belongs_to :photo, Orchestrator.Photos.Photo
    field :position, :integer, default: 0
    field :caption, :string
    field :done, :boolean, default: false
    # Only what's different from the collection's. See `Orchestrator.Facet`.
    embeds_one :print, Print, on_replace: :delete
  end

  def changeset(item, attrs) do
    item
    |> cast(attrs, [:caption, :done])
    |> validate_length(:caption, max: 2000)
  end
end
