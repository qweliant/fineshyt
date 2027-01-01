defmodule Orchestrator.Collections.Collection do
  @moduledoc "A named set of photos. See `Orchestrator.Collections`."

  use Ecto.Schema
  import Ecto.Changeset

  alias Orchestrator.Collections.{Item, Print, Type}

  schema "collections" do
    field :name, :string
    field :note, :string
    field :type, Ecto.Enum, values: Type.ids(), default: :set
    embeds_one :print, Print, on_replace: :update
    has_many :items, Item
    timestamps()
  end

  def changeset(collection, attrs) do
    collection
    |> cast(attrs, [:name, :note, :type])
    |> update_change(:name, &(&1 && String.trim(&1)))
    |> validate_required([:name], message: "Give it a name.")
    |> validate_required([:type])
    |> validate_length(:name, max: 100, message: "That name is too long.")
    |> unique_constraint(:name,
      name: :collections_name_index,
      message: "You already have a collection with that name."
    )
  end
end
