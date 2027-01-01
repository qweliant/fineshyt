defmodule Orchestrator.Collections.Export do
  @moduledoc "The facet for what an export puts in the folder."

  @behaviour Orchestrator.Facet

  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  embedded_schema do
    # `:originals` are the files from the camera, `:jpegs` the library's copies.
    field :files, Ecto.Enum, values: [:originals, :jpegs]
    field :stars, Ecto.Enum, values: [:any, :four]
    field :numbered, :boolean
  end

  @impl Orchestrator.Facet
  def root, do: %{files: :originals, stars: :any, numbered: false}

  @impl Orchestrator.Facet
  def changeset(export, attrs),
    do: Ecto.Changeset.cast(export, attrs, [:files, :stars, :numbered])
end
