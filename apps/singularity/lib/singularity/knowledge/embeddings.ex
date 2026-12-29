defmodule Singularity.Knowledge.Embeddings do
  @moduledoc """
  Optional OpenAI-compatible embeddings. Persist only unit vectors, separated
  by endpoint, model and output width. Indexing and reading share validation.
  No request, query text, credentials or response body is stored in a job.
  """

  alias Singularity.{HttpClient, Repo}

  @query_timeout 1_500
  @worker_timeout 15_000

  # This bounded, versioned projection is the only item text sent to the
  # configured provider. Long documents are still fully indexed lexically.
  @input """
  concat_ws(E'\\n', left(i.title, 256), left(i.external_id, 128),
            left(i.attributes->>'author', 128), left(i.attributes->>'isbn', 32),
            left(i.summary, 320), left(i.instruction, 256),
            left(coalesce(i.content, i.readme), 1024))
  """

  # A compact binary code permits a cheap Hamming shortlist before scoring
  # exact float vectors. Postgrex preserves non-byte-aligned bitstrings.
  def signature(vector) do
    for n <- vector, into: <<>>, do: <<if(n > 0, do: 1, else: 0)::1>>
  end

  def query_vector(text) do
    with {:ok, config} <- configuration(),
         namespace = namespace(config),
         true <- indexed?(namespace),
         {:ok, [vector]} <- request(config, [text], @query_timeout) do
      {:ok, namespace, vector}
    else
      _ -> :unavailable
    end
  end

  @doc "Process at most one batch. Expired failures rejoin behind unseen items."
  def backfill do
    case configuration() do
      {:ok, config} -> backfill(config)
      :disabled -> {:ok, :done}
    end
  end

  @doc false
  def configuration, do: Singularity.Knowledge.EmbeddingProfiles.current()

  @doc false
  def progress(config) do
    sql = """
    SELECT (SELECT count(*) FROM items),
           count(*) FILTER (WHERE coordinates IS NOT NULL),
           count(*) FILTER (WHERE retry_at IS NOT NULL)
    FROM knowledge_embeddings
    WHERE provider = $1 AND model = $2 AND dimensions = $3
    """

    [[total, indexed, retrying]] = Repo.query!(sql, namespace(config)).rows
    %{total: total, indexed: indexed, retrying: retrying, pending: total - indexed - retrying}
  end

  @doc false
  def clear_index!(config) do
    sql =
      "DELETE FROM knowledge_embeddings WHERE provider = $1 AND model = $2 AND dimensions = $3"

    Repo.query!(sql, namespace(config))
  end

  @doc false
  def namespace(config) do
    provider = :crypto.hash(:sha256, ["item-v1:", config[:url]]) |> Base.encode16()
    [provider, config[:model], config[:dimensions]]
  end

  defp indexed?(namespace) do
    sql = """
    SELECT 1 FROM knowledge_embeddings
    WHERE provider = $1 AND model = $2 AND dimensions = $3 AND coordinates IS NOT NULL
    LIMIT 1
    """

    Repo.query!(sql, namespace).num_rows > 0
  end

  defp backfill(config) do
    namespace = namespace(config)
    # Keep even high dimensional responses below the HTTP body budget.
    limit = min(16, div(65_536, config[:dimensions]))

    sql = """
    SELECT i.id, #{@input}, e.retry_at IS NOT NULL
    FROM items i LEFT JOIN knowledge_embeddings e
      ON e.item_id = i.id AND e.provider = $1 AND e.model = $2 AND e.dimensions = $3
    WHERE e.item_id IS NULL OR e.retry_at <= timezone('utc', now())
    ORDER BY e.retry_at NULLS FIRST, i.id
    LIMIT $4
    """

    case Repo.query!(sql, namespace ++ [limit]).rows do
      [] ->
        {:ok, :done}

      # Retry failures separately. A single bad input must not permanently
      # block every other member of its original batch.
      [[id, input, true] | _] ->
        index([[id, input]], namespace, config, :more)

      rows ->
        fresh = for [id, input, false] <- rows, do: [id, input]
        status = if length(rows) == limit or length(fresh) != length(rows), do: :more, else: :done
        index(fresh, namespace, config, status)
    end
  end

  defp index(rows, namespace, config, status) do
    texts = Enum.map(rows, fn [_id, input] -> input end)

    case request(config, texts, @worker_timeout) do
      {:ok, vectors} ->
        persist(rows, vectors, namespace)
        {:ok, status}

      {:error, reason} ->
        persist(rows, List.duplicate(nil, length(rows)), namespace)
        {:error, reason}
    end
  end

  # Never hold a database connection or row lock during a network call.
  # Lock and re-check the actual input before publishing, so edits or deletes
  # during the request cannot resurrect a stale semantic match.
  defp persist(rows, vectors, namespace) do
    sql = """
    INSERT INTO knowledge_embeddings (item_id, provider, model, dimensions, coordinates, signature, retry_at)
    SELECT i.id, $1, $2, $3, $4::real[], $7::varbit,
           CASE WHEN $4::real[] IS NULL THEN timezone('utc', now()) + interval '5 minutes' END
    FROM items i WHERE i.id = $5 AND (#{@input}) = $6
    FOR SHARE OF i
    ON CONFLICT (item_id, provider, model, dimensions)
    DO UPDATE SET coordinates = excluded.coordinates, signature = excluded.signature,
                  retry_at = excluded.retry_at
    WHERE knowledge_embeddings.coordinates IS NULL
    """

    Enum.zip(rows, vectors)
    |> Enum.each(fn {[id, input], vector} ->
      bits = if vector, do: signature(vector)
      Repo.query!(sql, namespace ++ [vector, id, input, bits], log: false)
    end)
  end

  @doc false
  def request(config, inputs, timeout) do
    headers = [{"content-type", "application/json"}, {"accept", "application/json"}]

    headers =
      case config[:api_key] do
        key when is_binary(key) and key != "" -> [{"authorization", "Bearer " <> key} | headers]
        _ -> headers
      end

    body = JSON.encode!(%{model: config[:model], input: inputs, encoding_format: "float"})

    case HttpClient.post(config[:url], headers, body, config[:adapter], timeout) do
      {:ok, %{status: 200, body: response}} -> decode(response, length(inputs), config)
      {:ok, %{status: status}} -> {:error, {:embedding_status, status}}
      {:error, _} -> {:error, :embedding_unavailable}
    end
  end

  defp decode(body, count, config) do
    with {:ok, %{"data" => data} = result} when is_list(data) and length(data) == count <-
           JSON.decode(body),
         true <- Map.get(result, "model", config[:model]) == config[:model] do
      by_index =
        for %{"index" => index, "embedding" => values} <- data,
            is_integer(index) and index >= 0 and index < count,
            is_list(values) and length(values) == config[:dimensions],
            into: %{},
            do: {index, normalize(values)}

      vectors = Enum.map(0..(count - 1), &Map.get(by_index, &1))
      if Enum.any?(vectors, &is_nil/1), do: {:error, :invalid_embeddings}, else: {:ok, vectors}
    else
      _ -> {:error, :invalid_embeddings}
    end
  end

  defp normalize(values) do
    if Enum.all?(values, &is_number/1) do
      norm = :math.sqrt(Enum.reduce(values, 0.0, &(&1 * &1 + &2)))
      if norm > 0.0, do: Enum.map(values, &(&1 / norm))
    end
  rescue
    ArithmeticError -> nil
  end
end
