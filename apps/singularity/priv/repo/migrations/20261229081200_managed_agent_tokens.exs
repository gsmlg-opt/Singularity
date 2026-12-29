defmodule Singularity.Repo.Migrations.ManagedAgentTokens do
  use Ecto.Migration

  def change do
    create table(:agent_tokens) do
      add :name, :string, size: 64, null: false
      add :digest, :binary, null: false
      add :generation, :integer, null: false, default: 1
      timestamps(type: :utc_datetime)
    end

    create unique_index(:agent_tokens, [:name])
    create unique_index(:agent_tokens, [:digest])

    create table(:agent_access_events) do
      add :slot, :integer, generated: "ALWAYS AS (id % 1000) STORED"
      add :operation, :string, null: false
      add :decision, :string, null: false
      # Keep the numerical identity after revocation, never a copy of the name or digest.
      add :token_id, :bigint
      add :generation, :integer
      timestamps(type: :utc_datetime, updated_at: false)
    end

    create unique_index(:agent_access_events, [:slot])
  end
end
