defmodule Singularity.Repo.Migrations.ItemHistory do
  use Ecto.Migration

  def up do
    alter table(:items) do
      add :revision, :bigint, null: false, default: 1
    end

    create table(:item_links) do
      add :from_id, references(:items, on_delete: :delete_all), null: false
      add :to_id, references(:items, on_delete: :delete_all), null: false
      timestamps(type: :utc_datetime, updated_at: false)
    end

    create constraint(:item_links, :distinct_items, check: "from_id <> to_id")
    create unique_index(:item_links, [:from_id, :to_id])
    create index(:item_links, [:to_id, :from_id])

    create table(:item_versions) do
      add :item_id, references(:items, on_delete: :delete_all), null: false
      add :revision, :bigint, null: false
      add :title, :text, null: false
      add :summary, :text
      add :content, :text
      add :readme, :text
      add :instruction, :text
      add :author, :text
      add :isbn, :text
      timestamps(type: :utc_datetime, updated_at: false)
    end

    create unique_index(:item_versions, [:item_id, :revision])

    # Archive the previous text in the writer's transaction, including raw
    # upserts by collectors. Timestamps, ranks and fetch status are not edits.
    execute """
    CREATE FUNCTION archive_knowledge_text() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO item_versions(item_id,revision,title,summary,content,readme,instruction,author,isbn,inserted_at)
        VALUES(OLD.id,OLD.revision,OLD.title,OLD.summary,OLD.content,OLD.readme,OLD.instruction,
               OLD.attributes->>'author',OLD.attributes->>'isbn', timezone('utc', now()));
      NEW.revision := OLD.revision + 1;
      RETURN NEW;
    END
    $$
    """

    execute """
    CREATE TRIGGER archive_knowledge_text BEFORE UPDATE ON items FOR EACH ROW WHEN (
      OLD.title IS DISTINCT FROM NEW.title OR OLD.summary IS DISTINCT FROM NEW.summary OR
      OLD.content IS DISTINCT FROM NEW.content OR OLD.instruction IS DISTINCT FROM NEW.instruction OR
      OLD.readme IS DISTINCT FROM NEW.readme OR OLD.attributes->>'author' IS DISTINCT FROM NEW.attributes->>'author' OR
      OLD.attributes->>'isbn' IS DISTINCT FROM NEW.attributes->>'isbn'
    ) EXECUTE FUNCTION archive_knowledge_text()
    """
  end

  def down do
    execute "DROP TRIGGER archive_knowledge_text ON items"
    execute "DROP FUNCTION archive_knowledge_text()"
    drop table(:item_versions)
    drop table(:item_links)
    alter table(:items), do: remove(:revision)
  end
end
