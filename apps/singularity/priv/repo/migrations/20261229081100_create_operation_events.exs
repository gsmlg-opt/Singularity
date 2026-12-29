defmodule Singularity.Repo.Migrations.CreateOperationEvents do
  use Ecto.Migration

  def change do
    create table(:operation_events) do
      add :operation, :string, null: false
      add :success, :boolean, null: false
      add :rows, :bigint
      add :files, :bigint
      timestamps(type: :utc_datetime, updated_at: false)
    end
  end
end
