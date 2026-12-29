defmodule Singularity.Knowledge.Reranker do
  @moduledoc "Optional reranking of a fixed hybrid prefix. Invalid permutations keep the original order."
  alias Singularity.HttpClient

  @window 30
  def window, do: @window

  def options(:hybrid, offset) when offset < @window do
    opts = Application.get_env(:singularity, __MODULE__, [])

    with url when is_binary(url) <- opts[:url],
         {:ok, %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil}} <- URI.new(url),
         true <- scheme in ~w(http https) and host not in [nil, ""],
         model when is_binary(model) and model != "" <- opts[:model] do
      opts
    else
      _ -> nil
    end
  end

  def options(_, _), do: nil

  def rank(results, _, nil), do: results

  def rank(results, query, opts) do
    {first, rest} = Enum.split(results, @window)
    {exact, candidates} = Enum.split_while(first, &elem(&1, 1))
    exact ++ reorder(candidates, query, opts) ++ rest
  end

  defp reorder([_, _ | _] = rows, query, opts) do
    docs =
      Enum.map(rows, fn {item, _} ->
        text = if item.passage, do: item.passage.text, else: item.summary || ""
        String.slice(item.title, 0, 256) <> "\n" <> String.slice(text, 0, 900)
      end)

    count = length(docs)
    body = JSON.encode!(%{model: opts[:model], query: query, documents: docs, top_n: count})
    headers = [{"content-type", "application/json"}]

    headers =
      case opts[:api_key] do
        key when is_binary(key) and key != "" -> [{"authorization", "Bearer " <> key} | headers]
        _ -> headers
      end

    with true <- byte_size(body) <= 512 * 1024,
         {:ok, %{status: 200, body: response}} <-
           HttpClient.post(opts[:url], headers, body, opts[:adapter], 1_500),
         {:ok, %{"results" => scores} = data} when is_list(scores) <- JSON.decode(response),
         true <- Map.get(data, "model", opts[:model]) == opts[:model],
         true <- length(scores) == count,
         indexes =
           for(
             %{"index" => i, "relevance_score" => s} <- scores,
             is_integer(i) and is_number(s),
             do: i
           ),
         true <- Enum.sort(indexes) == Enum.to_list(0..(count - 1)) do
      scores
      |> Enum.sort_by(fn s -> {-s["relevance_score"], s["index"]} end)
      |> Enum.map(&Enum.at(rows, &1["index"]))
    else
      _ -> rows
    end
  end

  defp reorder(rows, _, _), do: rows
end
