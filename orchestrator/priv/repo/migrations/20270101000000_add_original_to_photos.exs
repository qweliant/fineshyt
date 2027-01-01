defmodule Orchestrator.Repo.Migrations.AddOriginalToPhotos do
  use Ecto.Migration

  def change do
    alter table(:photos) do
      add :original, :map
    end
  end
end
