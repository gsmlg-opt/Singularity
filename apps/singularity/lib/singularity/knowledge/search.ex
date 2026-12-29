defmodule Singularity.Knowledge.Search do
  @moduledoc """
  Indexed literal and full-text search with optional reciprocal rank fusion.
  The exact identifier/title tier always wins. Ranking and pagination live
  in PostgreSQL, so a page never loads full documents or stored vectors.
  """

  alias Singularity.Knowledge.{Embeddings, Item}
  alias Singularity.Repo

  @spec search(String.t(), pos_integer(), pos_integer(), :lexical | :hybrid) ::
          {[Item.t()], boolean()}
  def search(q, page, per_page, mode \\ :hybrid)
      when is_binary(q) and page > 0 and per_page > 0 and mode in [:lexical, :hybrid] do
    case String.trim(q) do
      "" -> {[], false}
      text -> find(text, page, per_page, mode)
    end
  end

  defp find(text, page, per_page, mode) do
    exact = escape(text)
    identifier = String.replace(exact, ~r/^(?:rfc\s*)?([0-9]+)$/i, "rfc\\1")
    patterns = Enum.map(String.split(text), &("%" <> escape(&1) <> "%"))

    args = [
      Enum.max_by(patterns, &byte_size/1),
      patterns,
      identifier,
      exact,
      text,
      String.replace(text, "/", " "),
      per_page + 1,
      (page - 1) * per_page
    ]

    query =
      case mode == :hybrid && Embeddings.query_vector(text) do
        {:ok, namespace, vector} ->
          {hybrid_sql(), args ++ namespace ++ [vector, Embeddings.signature(vector)]}

        _disabled_or_unavailable ->
          {lexical_sql(), args}
      end

    {sql, values} = query
    %{columns: columns, rows: rows} = Repo.query!(sql, values, log: false)
    {selected, remaining} = Enum.split(rows, per_page)
    {Enum.map(selected, &Repo.load(Item, {columns, &1})), remaining != []}
  end

  defp escape(text), do: String.replace(text, ~r/[\\%_]/, "\\\\\\0")

  # The additional predicate on the longest term lets pg_trgm restrict the
  # candidates before testing ILIKE ALL. Keep the GIN array probes independent
  # of the metadata filter, including both interpretations of a repository path.
  @lexical """
  WITH candidate_ids AS (
    SELECT id FROM items
    WHERE knowledge_metadata(title, external_id, summary, attributes) ILIKE $1
      AND knowledge_metadata(title, external_id, summary, attributes) ILIKE ALL ($2::text[])
    UNION
    SELECT id FROM items
    WHERE (cardinality(knowledge_tokens($5)) > 0 AND search_terms @> knowledge_tokens($5))
       OR ($5 <> $6 AND cardinality(knowledge_tokens($6)) > 0
                    AND search_terms @> knowledge_tokens($6))
  ), lexical AS (
    SELECT id, first_seen_at,
      CASE
        WHEN external_id ILIKE $3 OR title ILIKE $4 THEN 0
        WHEN concat_ws(' ', title, external_id) ILIKE ALL ($2::text[]) THEN 1
        WHEN knowledge_metadata(title, external_id, summary, attributes) ILIKE ALL ($2::text[]) THEN 2
        ELSE 3
      END AS tier
    FROM items JOIN candidate_ids USING (id)
  )
  """

  @fields "i.id, i.kind, i.title, i.external_id, i.summary, i.attributes, i.url, i.revision"

  defp lexical_sql do
    @lexical <>
      """
      SELECT #{@fields}
      FROM lexical l JOIN items i USING (id)
      ORDER BY l.tier, l.first_seen_at DESC, l.id DESC
      LIMIT $7 OFFSET $8
      """
  end

  # Unit vectors make dot product equal cosine similarity. Only the selected
  # provider, model and dimensionality participate. Materialize once to prevent
  # PostgreSQL recomputing the dot product for filter, rank and sort.
  defp hybrid_sql do
    @lexical <>
      """
      , lexical_rank AS (
        SELECT id, tier, row_number() OVER (ORDER BY tier, first_seen_at DESC, id DESC) AS pos
        FROM lexical
      ), shortlist AS MATERIALIZED (
        SELECT item_id, coordinates FROM knowledge_embeddings
        WHERE provider = $9 AND model = $10 AND dimensions = $11 AND coordinates IS NOT NULL
        ORDER BY bit_count(signature # $13::varbit), item_id DESC LIMIT 512
      ), scored AS MATERIALIZED (
        SELECT item_id AS id,
               (SELECT sum(a::float8 * b) FROM unnest(coordinates, $12::real[]) AS v(a, b)) AS score
        FROM shortlist
      ), semantic_rank AS (
        SELECT id, row_number() OVER (ORDER BY score DESC, id DESC) AS pos
        FROM scored WHERE score >= 0.5
        ORDER BY score DESC, id DESC LIMIT 100
      )
      SELECT #{@fields}
      FROM lexical_rank l FULL JOIN semantic_rank s USING (id)
      JOIN items i USING (id)
      ORDER BY coalesce(l.tier = 0, false) DESC,
               coalesce(1.0 / (60 + l.pos), 0) + coalesce(1.0 / (60 + s.pos), 0) DESC,
               l.pos ASC NULLS LAST, i.first_seen_at DESC, i.id DESC
      LIMIT $7 OFFSET $8
      """
  end
end
