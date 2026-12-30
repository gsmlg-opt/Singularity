defmodule Singularity.Repo.Migrations.EnglishWikipedia do
  use Ecto.Migration

  def change do
    create unique_index(:sources, [:kind], where: "kind = 'wikipedia'", name: :one_wikipedia)

    create table(:wikipedia_snapshots) do
      add :version, :text, null: false
      add :date_modified, :text, null: false
      add :record_count, :bigint, null: false
      add :prefix_digest, :binary
      add :processed, :bigint, null: false, default: 0
      add :article_count, :bigint, null: false, default: 0
      add :state, :text, null: false, default: "staging"
    end

    create unique_index(:wikipedia_snapshots, [:version])
    create unique_index(:wikipedia_snapshots, [:state], where: "state IN ('active','previous')")

    create table(:wikipedia_articles) do
      add :page_id, :bigint, null: false
      add :revision_id, :bigint, null: false
      add :title, :text, null: false
      add :abstract, :text, null: false
      add :qid, :text
      add :body, :text, null: false
      add :payload, :text, null: false

      add :search_terms, {:array, :text},
        generated: """
        ALWAYS AS (knowledge_search_lexemes(
          title || ' ' || coalesce(qid, '') || ' ' || abstract || ' ' || body
        )) STORED
        """
    end

    create unique_index(:wikipedia_articles, [:page_id, :revision_id])
    create index(:wikipedia_articles, [:search_terms], using: :gin)
    create index(:wikipedia_articles, ["lower(title)"])

    create table(:wikipedia_members) do
      add :snapshot_id, references(:wikipedia_snapshots, on_delete: :delete_all), null: false
      add :page_id, :bigint, null: false
      add :revision_id, :bigint, null: false
      add :article_id, references(:wikipedia_articles), null: false
    end

    create unique_index(:wikipedia_members, [:snapshot_id, :page_id])
    create index(:wikipedia_members, [:article_id])
  end
end
