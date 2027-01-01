defmodule Orchestrator.Repo.Migrations.AddExportFacetToCollections do
  use Ecto.Migration

  def change do
    alter table(:collections) do
      add :export, :map
    end
  end
end
