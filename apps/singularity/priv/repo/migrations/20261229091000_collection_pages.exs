defmodule Singularity.Repo.Migrations.CollectionPages do
  use Ecto.Migration

  def change do
    alter table(:fetch_runs) do
      add :mode, :text, null: false, default: "sync"
      add :pending, :boolean, null: false, default: false
      add :scope, :text
      add :cursor, :map
      add :replay_from, :bigint
      add :replayable, :boolean, null: false, default: false
      add :page_count, :integer, null: false, default: 0
      add :byte_count, :bigint, null: false, default: 0
      add :duplicate_count, :integer, null: false, default: 0
      add :unchanged_count, :integer, null: false, default: 0
    end

    create unique_index(:fetch_runs, [:source_id],
             where: "pending",
             name: :one_pending_collection
           )

    create index(:fetch_runs, [:source_id, :scope, :id])

    create table(:collection_bodies) do
      add :digest, :text, null: false
      add :bytes, :integer, null: false
      add :body, :binary, null: false
    end

    create unique_index(:collection_bodies, [:digest])

    create constraint(:collection_bodies, :bounded_body,
             check:
               "octet_length(body) = bytes AND bytes BETWEEN 0 AND 16777216 AND digest = encode(sha256(body), 'hex')"
           )

    create table(:collection_pages) do
      add :fetch_run_id, references(:fetch_runs, on_delete: :delete_all), null: false
      add :body_id, references(:collection_bodies), null: false
      add :position, :integer, null: false
      add :cursor, :map, null: false
      add :cursor_key, :text, null: false
      add :validators, :map, null: false
      add :cached, :boolean, null: false
      add :entries, :integer, null: false
    end

    create unique_index(:collection_pages, [:fetch_run_id, :position])
    create unique_index(:collection_pages, [:fetch_run_id, :cursor_key])
    create index(:collection_pages, [:body_id])

    create table(:collection_members) do
      add :fetch_run_id, references(:fetch_runs, on_delete: :delete_all), null: false
      add :page_id, references(:collection_pages, on_delete: :delete_all), null: false
      add :item_id, references(:items, on_delete: :delete_all), null: false
    end

    create unique_index(:collection_members, [:fetch_run_id, :item_id])
    create index(:collection_members, [:item_id])
    create index(:collection_members, [:page_id])
  end
end
