defmodule Singularity.Repo.Migrations.SourceDownloads do
  use Ecto.Migration

  def change do
    alter table(:sources) do
      add :download, :map
    end
  end
end
