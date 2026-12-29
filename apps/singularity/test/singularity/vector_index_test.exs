defmodule Singularity.VectorIndexTest do
  use Singularity.DataCase, async: false
  import Singularity.Fixtures

  alias Singularity.Knowledge.{Chunks, Embeddings, VectorIndex}

  test "the signature path ranks candidates without an extension or any index installation" do
    {near, far} = embeddings(3)
    assert {:signature, sql} = VectorIndex.shortlist(3)
    assert sql =~ "bit_count"
    assert [near, far] == candidates(:signature, sql, 3)
  end

  test "unsupported widths cannot reach either SQL interpolation or DDL" do
    for width <- [0, -1, 4001, 8192, 2.5, "2", "1; SELECT 1"] do
      assert {:signature, _} = VectorIndex.shortlist(width)
      assert_raise FunctionClauseError, fn -> VectorIndex.install!(width) end
    end
  end

  if System.get_env("PGVECTOR_TEST") == "1" do
    test "real vector and halfvec indexes rank only the requested namespace and width" do
      for {width, type} <- [{3, "vector"}, {2000, "vector"}, {2001, "halfvec"}, {4000, "halfvec"}] do
        {near, far} = embeddings(width)
        # SQL Sandbox wraps this test in a transaction. PostgreSQL disallows
        # concurrent index builds there. Production always uses CONCURRENTLY.
        index = VectorIndex.install!(width, concurrently: false)
        assert ^index = VectorIndex.install!(width, concurrently: false)
        assert {:hnsw, sql} = VectorIndex.shortlist(width)
        assert sql =~ "coordinates::#{type}(#{width})"
        assert [near, far] == candidates(:hnsw, sql, width)
        Repo.query!("DROP INDEX #{index}")
        assert {:signature, _} = VectorIndex.shortlist(width)
      end
    end
  end

  defp embeddings(width) do
    near = project_fixture()
    far = project_fixture()
    Chunks.refresh(24)
    query = unit(width)
    insert(near.id, "mock", "model", query)
    insert(far.id, "mock", "model", Enum.reverse(query))
    insert(far.id, "other", "model", query)
    insert(far.id, "mock", "other", query)
    {near.id, far.id}
  end

  defp unit(width), do: [1.0 | List.duplicate(0.0, width - 1)]

  defp insert(id, provider, model, coordinates) do
    sql = """
    INSERT INTO knowledge_embeddings
      (item_id, chunk_id, provider, model, dimensions, coordinates, signature)
    SELECT item_id, id, $2, $3, $4, $5::real[], $6::varbit
    FROM knowledge_chunks WHERE item_id = $1 AND ordinal = 0
    """

    args = [
      id,
      provider,
      model,
      length(coordinates),
      coordinates,
      Embeddings.signature(coordinates)
    ]

    assert Repo.query!(sql, args).num_rows == 1
  end

  defp candidates(mode, suffix, width) do
    # Bind the lexical parameter slots so the actual production SQL fragment
    # runs unmodified, including the real[] parameter used for exact reranking.
    sql = """
    WITH inputs AS (
      SELECT $1::text, $2::text, $3::text, $4::text, $5::text,
             $6::text, $7::text, $8::text, $12::real[]
    )
    SELECT item_id, chunk_id, coordinates FROM knowledge_embeddings
    WHERE provider = $9 AND model = $10 AND dimensions = $11 AND coordinates IS NOT NULL
    #{suffix}
    """

    query = unit(width)
    args = List.duplicate(nil, 8) ++ ["mock", "model", width, query]
    args = if mode == :signature, do: args ++ [Embeddings.signature(query)], else: args
    Enum.map(Repo.query!(sql, args).rows, fn [id, _, _] -> id end)
  end
end
