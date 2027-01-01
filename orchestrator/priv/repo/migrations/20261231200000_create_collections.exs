defmodule Orchestrator.Repo.Migrations.CreateCollections do
  use Ecto.Migration

  def change do
    create table(:collections) do
      add :name, :string, null: false
      add :note, :text
      timestamps()
    end

    # "Early work" and "early work" are the same collection.
    create unique_index(:collections, ["name COLLATE NOCASE"], name: :collections_name_index)

    create table(:collection_photos) do
      add :collection_id, references(:collections, on_delete: :delete_all), null: false
      add :photo_id, references(:photos, on_delete: :delete_all), null: false
    end

    create unique_index(:collection_photos, [:collection_id, :photo_id])
    create index(:collection_photos, [:photo_id])
  end
end
