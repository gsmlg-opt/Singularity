defmodule Singularity.Repo.Migrations.HybridSearch do
  use Ecto.Migration

  # Keep both the original PostgreSQL lexer for non-Han text and its fallback for
  # documents above the tsvector size limit. Search indexes contain no positions.
  def up do
    execute "CREATE EXTENSION IF NOT EXISTS pg_trgm"

    execute """
    CREATE FUNCTION knowledge_metadata(title text, identifier text, summary text, attrs jsonb)
    RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
      SELECT title || ' ' || identifier || ' ' || coalesce(summary, '') || ' ' ||
             coalesce(attrs->>'number', '') || ' ' || coalesce(attrs->>'author', '') || ' ' ||
             coalesce(attrs->>'isbn', '') || ' ' ||
             translate(coalesce(attrs->>'isbn', ''), '- ', '')
    $$
    """

    execute """
    CREATE FUNCTION knowledge_tokens(document text) RETURNS text[]
    LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $$
    DECLARE
      han constant text := '[㐀-䶿一-鿿豈-﫿𠀀-𮯟]+';
      words text[];
    BEGIN
      IF document COLLATE "C" !~ han THEN
        RETURN knowledge_search_lexemes(document);
      END IF;

      words := knowledge_search_lexemes(regexp_replace(document COLLATE "C", han, ' ', 'g'));
      -- Keep characters and overlapping pairs within each uninterrupted Han run.
      -- Splitting each run once avoids quadratic substring scans over UTF-8.
      RETURN words || ARRAY(
        SELECT DISTINCT token
        FROM regexp_matches(document COLLATE "C", han, 'g') AS spans(run)
        CROSS JOIN LATERAL (
          SELECT c, lead(c) OVER (ORDER BY pos) AS following
          FROM unnest(string_to_array(run[1], NULL)) WITH ORDINALITY AS letters(c, pos)
        ) AS pairs
        CROSS JOIN LATERAL (VALUES (c), (c || following)) AS grams(token)
        WHERE token IS NOT NULL
      );
    END
    $$
    """

    execute """
    CREATE INDEX items_metadata_trgm
      ON items USING gin(knowledge_metadata(title, external_id, summary, attributes) gin_trgm_ops)
    """

    replace_terms("""
    knowledge_tokens(
      translate(knowledge_metadata(title, external_id, NULL, attributes), '/', ' ') ||
      ' ' || coalesce(summary, '') || ' ' || coalesce(content, '') ||
      ' ' || coalesce(readme, '') || ' ' || coalesce(instruction, '')
    )
    """)

    create table(:knowledge_embeddings, primary_key: false) do
      add :item_id, references(:items, on_delete: :delete_all), primary_key: true
      add :provider, :text, primary_key: true
      add :model, :text, primary_key: true
      add :dimensions, :integer, primary_key: true
      add :signature, :varbit
      add :coordinates, {:array, :real}
      add :retry_at, :utc_datetime_usec
    end

    create constraint(:knowledge_embeddings, :consistent_embedding,
             check: """
             dimensions BETWEEN 1 AND 8192 AND
             ((coordinates IS NULL AND signature IS NULL AND retry_at IS NOT NULL) OR
              (coordinates IS NOT NULL AND signature IS NOT NULL AND retry_at IS NULL AND
               bit_length(signature) = dimensions AND
               array_ndims(coordinates) = 1 AND cardinality(coordinates) = dimensions))
             """
           )

    create index(:knowledge_embeddings, [:provider, :model, :dimensions])

    execute """
    CREATE FUNCTION invalidate_knowledge_embeddings() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      DELETE FROM knowledge_embeddings WHERE item_id = NEW.id;
      RETURN NULL;
    END
    $$
    """

    # Dirty items are exactly those without a cached vector for the configured
    # namespace. Disabled installations never accumulate rows just to mark work.
    execute """
    CREATE TRIGGER invalidate_knowledge_embeddings
    AFTER UPDATE OF title, external_id, summary, attributes, instruction, readme, content ON items
    FOR EACH ROW WHEN (
      OLD.title IS DISTINCT FROM NEW.title OR
      OLD.external_id IS DISTINCT FROM NEW.external_id OR
      OLD.summary IS DISTINCT FROM NEW.summary OR
      OLD.attributes->>'author' IS DISTINCT FROM NEW.attributes->>'author' OR
      OLD.attributes->>'isbn' IS DISTINCT FROM NEW.attributes->>'isbn' OR
      OLD.instruction IS DISTINCT FROM NEW.instruction OR
      OLD.readme IS DISTINCT FROM NEW.readme OR
      OLD.content IS DISTINCT FROM NEW.content
    ) EXECUTE FUNCTION invalidate_knowledge_embeddings()
    """
  end

  def down do
    execute "DROP TRIGGER invalidate_knowledge_embeddings ON items"
    execute "DROP FUNCTION invalidate_knowledge_embeddings()"
    drop table(:knowledge_embeddings)

    replace_terms("""
    knowledge_search_lexemes(
      translate(title || ' ' || external_id, '/', ' ') || ' ' ||
      coalesce(attributes->>'number', '') || ' ' ||
      coalesce(summary, '') || ' ' || coalesce(content, '') || ' ' ||
      coalesce(readme, '') || ' ' || coalesce(instruction, '')
    )
    """)

    execute "DROP INDEX items_metadata_trgm"
    execute "DROP FUNCTION knowledge_tokens(text)"
    execute "DROP FUNCTION knowledge_metadata(text, text, text, jsonb)"
    # pg_trgm may be in use by unrelated indexes.
  end

  defp replace_terms(expression) do
    execute "ALTER TABLE items DROP COLUMN search_terms"

    execute """
    ALTER TABLE items ADD COLUMN search_terms text[] GENERATED ALWAYS AS (#{expression}) STORED
    """

    create index(:items, [:search_terms], using: :gin)
  end
end
