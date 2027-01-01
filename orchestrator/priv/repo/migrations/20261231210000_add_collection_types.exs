defmodule Orchestrator.Repo.Migrations.AddCollectionTypes do
  use Ecto.Migration

  def change do
    alter table(:collections) do
      add :type, :string, null: false, default: "set"
      # The print settings its photos use unless they have their own.
      add :print, :map
    end

    alter table(:collection_photos) do
      add :position, :integer, null: false, default: 0
      add :caption, :text
      add :done, :boolean, null: false, default: false
      add :print, :map
    end

    # Photos already in collections keep the order they were added in.
    execute "UPDATE collection_photos SET position = id", "SELECT 1"
  end
end
