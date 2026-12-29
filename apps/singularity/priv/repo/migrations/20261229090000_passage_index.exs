defmodule Singularity.Repo.Migrations.PassageIndex do
  use Ecto.Migration

  def up do
    alter table(:item_versions) do
      add :source_locations, :map
    end

    create table(:knowledge_chunks) do
      add :item_id, references(:items, on_delete: :delete_all), null: false
      add :revision, :bigint, null: false
      add :ordinal, :integer, null: false
      add :section, :text, null: false
      add :body, :text, null: false
      add :sha256, :text, null: false
      add :start_offset, :integer, null: false
      add :size, :integer, null: false
      add :paragraph, :integer, null: false
      add :chapter, :text
      add :page, :integer
    end

    execute """
    ALTER TABLE knowledge_chunks ADD COLUMN search_terms text[]
    GENERATED ALWAYS AS (knowledge_tokens(body)) STORED
    """

    create unique_index(:knowledge_chunks, [:item_id, :ordinal])
    create index(:knowledge_chunks, [:search_terms], using: :gin)

    # Whole-item embeddings have no meaningful passage ID. Only the derived
    # cache is invalidated. Both workers refill it without modifying originals.
    execute "TRUNCATE knowledge_embeddings"
    execute "ALTER TABLE knowledge_embeddings DROP CONSTRAINT knowledge_embeddings_pkey"

    alter table(:knowledge_embeddings) do
      add :chunk_id, references(:knowledge_chunks, on_delete: :delete_all), null: false
    end

    execute "ALTER TABLE knowledge_embeddings ADD PRIMARY KEY (chunk_id, provider, model, dimensions)"

    create index(:knowledge_embeddings, [:item_id])

    execute """
    CREATE FUNCTION invalidate_knowledge_chunks() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF OLD.revision <> NEW.revision AND OLD.attributes ? 'content_locations' THEN
        UPDATE item_versions SET source_locations = jsonb_build_object(
          'content_locations', OLD.attributes->'content_locations'
        ) WHERE item_id = OLD.id AND revision = OLD.revision;
      END IF;
      DELETE FROM knowledge_chunks WHERE item_id = NEW.id;
      RETURN NULL;
    END
    $$
    """

    execute """
    CREATE TRIGGER invalidate_knowledge_chunks AFTER UPDATE ON items FOR EACH ROW WHEN (
      OLD.revision IS DISTINCT FROM NEW.revision OR
      OLD.external_id IS DISTINCT FROM NEW.external_id OR
      OLD.attributes->'content_locations' IS DISTINCT FROM NEW.attributes->'content_locations'
    ) EXECUTE FUNCTION invalidate_knowledge_chunks()
    """
  end

  def down do
    execute "DROP TRIGGER invalidate_knowledge_chunks ON items"
    execute "DROP FUNCTION invalidate_knowledge_chunks()"
    execute "TRUNCATE knowledge_embeddings"
    drop index(:knowledge_embeddings, [:item_id])
    execute "ALTER TABLE knowledge_embeddings DROP COLUMN chunk_id"

    execute "ALTER TABLE knowledge_embeddings ADD PRIMARY KEY (item_id, provider, model, dimensions)"

    drop table(:knowledge_chunks)

    alter table(:item_versions) do
      remove :source_locations
    end
  end
end
