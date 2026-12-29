defmodule Singularity.Knowledge.Search do
  @moduledoc """
  Indexed literal and full-text search with optional reciprocal rank fusion.
  The exact identifier/title tier always wins. Ranking and pagination live
  in PostgreSQL, so a page never loads full documents or stored vectors.
  """

  alias Singularity.Knowledge.{Dictionary, Embeddings, Item, Reranker, VectorIndex}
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

    variants = Dictionary.variants(text)
    offset = (page - 1) * per_page
    opts = Reranker.options(mode, offset)
    first = if opts, do: 0, else: offset
    count = if opts, do: max(Reranker.window(), offset + per_page), else: per_page

    args = [
      Enum.max_by(patterns, &byte_size/1),
      patterns,
      identifier,
      exact,
      text,
      variants,
      count + 1,
      first
    ]

    query =
      case mode == :hybrid && Embeddings.query_vector(text) do
        {:ok, namespace, vector} ->
          {method, order} = VectorIndex.shortlist(length(vector))
          extra = if method == :signature, do: [Embeddings.signature(vector)], else: []
          {hybrid_sql(order), args ++ namespace ++ [vector] ++ extra}

        _disabled_or_unavailable ->
          {lexical_sql(), args}
      end

    {sql, values} = query
    %{columns: columns, rows: rows} = Repo.query!(sql, values, log: false)
    {fields, _} = Enum.split(columns, -2)
    {loaded, extra} = Enum.split(rows, count)

    ranked =
      loaded
      |> Enum.map(fn values ->
        {data, [hit, pinned]} = Enum.split(values, -2)
        {Repo.load(Item, {fields, data}), hit, pinned}
      end)
      |> passages(text, variants)
      |> Reranker.rank(text, opts)
      |> Enum.drop(offset - first)

    {selected, remaining} = Enum.split(ranked, per_page)
    {Enum.map(selected, &elem(&1, 0)), remaining != [] or extra != []}
  end

  # Hydrate at most one match per result without returning whole documents.
  # The second statement may race an edit. A revision mismatch gives no
  # passage instead of attaching a newer excerpt to an older search result.
  defp passages([], _, _), do: []

  defp passages(results, text, variants) do
    ids = Enum.map(results, fn {item, _, _} -> item.id end)
    revisions = Enum.map(results, fn {item, _, _} -> item.revision end)
    hits = Enum.map(results, &elem(&1, 1))

    sql = """
    WITH terms AS MATERIALIZED (
      SELECT knowledge_tokens(term) AS words FROM unnest($5::text[]) AS q(term)
    ), candidates AS (
      SELECT c.id FROM terms t
      JOIN knowledge_chunks c ON c.search_terms @> t.words
      WHERE cardinality(t.words) > 0 AND c.item_id = ANY($1::bigint[])
      UNION
      SELECT unnest($3::bigint[])
      UNION
      SELECT c.id FROM knowledge_chunks c
      WHERE c.item_id = ANY($1::bigint[]) AND NOT EXISTS (
        SELECT 1 FROM terms WHERE cardinality(words) > 0
      ) AND c.body ILIKE $4
    )
    SELECT DISTINCT ON (w.id) w.id, w.rev, c.section, c.start_offset, c.size, c.sha256,
           c.body, c.chapter, c.page, c.paragraph
    FROM unnest($1::bigint[], $2::bigint[], $3::bigint[]) AS w(id, rev, hit)
    JOIN knowledge_chunks c ON c.item_id = w.id AND c.revision = w.rev
    JOIN candidates matched ON c.id = matched.id
    ORDER BY w.id, (c.body ILIKE $4) DESC, (c.id = w.hit) DESC, c.ordinal
    """

    args = [ids, revisions, hits, "%" <> escape(text) <> "%", [text | variants]]

    literal = Regex.compile!(Regex.escape(text), "iu")

    passages =
      Repo.query!(sql, args, log: false).rows
      |> Map.new(fn
        [id, rev, section, offset, size, sha, body, chapter, page, paragraph] ->
          citation = %{
            id: id,
            revision: rev,
            section: section,
            offset: offset,
            limit: size,
            sha256: sha
          }

          passage = %{
            text: body,
            citation: citation,
            chapter: chapter,
            page: page,
            paragraph: paragraph
          }

          {id, focus(passage, literal)}
      end)

    Enum.map(results, fn {item, _, pinned} ->
      {%{item | passage: passages[item.id]}, pinned}
    end)
  end

  # A literal match can be narrowed to the matching paragraph. Keep the full
  # window for semantic hits, token matches and phrases spanning paragraphs.
  defp focus(%{text: body, citation: c} = passage, match) do
    sections = Regex.split(~r/\r?\n(?:[ \t]*\r?\n)+/u, body, include_captures: true)

    sections
    |> Enum.with_index()
    |> Enum.reduce_while({0, nil}, fn {part, idx}, {offset, _} ->
      length = String.length(part)

      if rem(idx, 2) == 0 and Regex.match?(match, part) do
        pinned = %{c | offset: c.offset + offset, limit: length}

        {:halt,
         {offset,
          %{passage | text: part, citation: pinned, paragraph: passage.paragraph + div(idx, 2)}}}
      else
        {:cont, {offset + length, nil}}
      end
    end)
    |> elem(1)
    |> Kernel.||(passage)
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
    UNION
    SELECT i.id FROM unnest($6::text[]) AS v(term) JOIN items i
      ON i.search_terms @> knowledge_tokens(v.term)
    WHERE cardinality(knowledge_tokens(v.term)) > 0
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

  @fields "i.id, i.kind, i.title, i.external_id, i.summary, (i.attributes - 'content_locations') AS attributes, i.url, i.revision"

  defp lexical_sql do
    @lexical <>
      """
      SELECT #{@fields}, NULL::bigint AS hit, (l.tier = 0) AS pinned
      FROM lexical l JOIN items i USING (id)
      ORDER BY l.tier, l.first_seen_at DESC, l.id DESC
      LIMIT $7 OFFSET $8
      """
  end

  # Unit vectors make dot product equal cosine similarity. Only the selected
  # provider, model and dimensionality participate. Materialize once to prevent
  # PostgreSQL recomputing the dot product for filter, rank and sort.
  defp hybrid_sql(order) do
    @lexical <>
      """
      , lexical_rank AS (
        SELECT id, tier, row_number() OVER (ORDER BY tier, first_seen_at DESC, id DESC) AS pos
        FROM lexical
      ), shortlist AS MATERIALIZED (
        SELECT item_id, chunk_id, coordinates FROM knowledge_embeddings
        WHERE provider = $9 AND model = $10 AND dimensions = $11 AND coordinates IS NOT NULL
        #{order}
      ), scored AS MATERIALIZED (
        SELECT item_id AS id, chunk_id,
               (SELECT sum(a::float8 * b) FROM unnest(coordinates, $12::real[]) AS v(a, b)) AS score
        FROM shortlist
      ), best AS (
        SELECT DISTINCT ON (id) id, chunk_id, score FROM scored WHERE score >= 0.5
        ORDER BY id, score DESC, chunk_id
      ), semantic_rank AS (
        SELECT id, chunk_id, row_number() OVER (ORDER BY score DESC, id DESC) AS pos
        FROM best
        ORDER BY score DESC, id DESC LIMIT 100
      )
      SELECT #{@fields}, s.chunk_id AS hit, coalesce(l.tier = 0, false) AS pinned
      FROM lexical_rank l FULL JOIN semantic_rank s USING (id)
      JOIN items i USING (id)
      ORDER BY coalesce(l.tier = 0, false) DESC,
               coalesce(1.0 / (60 + l.pos), 0) + coalesce(1.0 / (60 + s.pos), 0) DESC,
               l.pos ASC NULLS LAST, i.first_seen_at DESC, i.id DESC
      LIMIT $7 OFFSET $8
      """
  end
end
