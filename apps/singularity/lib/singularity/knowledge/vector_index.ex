defmodule Singularity.Knowledge.VectorIndex do
  @moduledoc """
  Optional pgvector acceleration for the semantic shortlist. Only the release
  command installs indexes. Postgrex always sends and receives real arrays.
  """
  alias Singularity.Repo

  @signature {:signature,
              "ORDER BY bit_count(signature # $13::varbit), item_id DESC, chunk_id LIMIT 512"}

  @doc "SQL suffix for the filtered embedding query. Only the signature path binds $13."
  @spec shortlist(integer()) :: {:hnsw | :signature, String.t()}
  def shortlist(dimensions) when dimensions in 1..4000 do
    if ready?(dimensions) do
      cast = "#{type(dimensions)}(#{dimensions})"

      {:hnsw,
       """
       AND dimensions = #{dimensions}
       ORDER BY coordinates::#{cast} <=> $12::real[]::#{cast} LIMIT 512
       """}
    else
      @signature
    end
  end

  def shortlist(_), do: @signature

  defp ready?(dimensions) do
    # Missing extension types must not appear as SQL casts during discovery.
    sql = """
    SELECT EXISTS (
      SELECT FROM pg_catalog.pg_index i
      JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid
      JOIN pg_catalog.pg_am am ON am.oid = c.relam
      WHERE i.indexrelid = pg_catalog.to_regclass($1::text)
        AND i.indrelid = 'knowledge_embeddings'::regclass
        AND i.indisvalid AND i.indisready AND am.amname = 'hnsw'
        AND pg_catalog.to_regtype($2::text) IS NOT NULL
    )
    """

    Repo.query!(sql, [name(dimensions), type(dimensions)]).rows == [[true]]
  end

  defp type(dimensions) when dimensions <= 2000, do: "vector"
  defp type(_dimensions), do: "halfvec"
  defp name(dimensions), do: "knowledge_embeddings_hnsw_#{dimensions}"

  @doc "Release command. Start only the repo without application workers."
  def run! do
    Application.load(:singularity)
    dimensions = System.fetch_env!("SINGULARITY_VECTOR_DIMENSIONS") |> String.to_integer()

    {:ok, index, _} =
      Ecto.Migrator.with_repo(Repo, fn _repo -> install!(dimensions) end)

    IO.puts("HNSW index #{index} is ready.")
  end

  @doc false
  def install!(dimensions, opts \\ []) when dimensions in 1..4000 do
    index = name(dimensions)
    type = type(dimensions)
    mode = if Keyword.get(opts, :concurrently, true), do: "CONCURRENTLY", else: ""

    # Keep the literal dimension predicate in sync with shortlist/1 so that
    # PostgreSQL can use the partial index even with a generic prepared plan.
    sql = """
    CREATE INDEX #{mode} IF NOT EXISTS #{index}
    ON knowledge_embeddings USING hnsw
    ((coordinates::#{type}(#{dimensions})) #{type}_cosine_ops)
    WHERE dimensions = #{dimensions} AND coordinates IS NOT NULL
    """

    Repo.query!("CREATE EXTENSION IF NOT EXISTS vector", [], timeout: :infinity)
    Repo.query!(sql, [], timeout: :infinity)

    unless ready?(dimensions) do
      raise "Check #{index} for an interrupted build or a conflicting name before retrying"
    end

    index
  end
end
