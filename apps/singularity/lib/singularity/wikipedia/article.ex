defmodule Singularity.Wikipedia.Article do
  @moduledoc """
  Wikimedia Enterprise Structured Contents for enwiki_namespace_0.

  The original tree stays intact for attribution, links, infoboxes and tables.
  The reader and full-text index share a plain-text projection of section parts.
  """

  @spec parse!(binary()) :: map()
  def parse!(line) do
    with {:ok,
          %{
            "is_part_of" => %{"identifier" => "enwiki"},
            "name" => name,
            "identifier" => page,
            "version" => %{"identifier" => revision}
          } = payload} <- JSON.decode(line),
         true <- page in 1..9_223_372_036_854_775_807 and revision in 1..9_223_372_036_854_775_807,
         true <- valid_scope?(payload),
         title when title != "" <- text(name) do
      abstract = text(payload["abstract"])

      body =
        payload
        |> sections()
        |> Enum.flat_map(&[&1.title, &1.text])
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n\n")

      %{
        page_id: page,
        revision_id: revision,
        title: title,
        abstract: abstract,
        qid: qid(payload["main_entity"]),
        body: if(body == "", do: abstract, else: body),
        payload: payload
      }
    else
      _ -> invalid!()
    end
  end

  defp valid_scope?(payload) do
    (is_nil(payload["namespace"]) or match?(%{"identifier" => 0}, payload["namespace"])) and
      (is_nil(payload["in_language"]) or match?(%{"identifier" => "en"}, payload["in_language"]))
  end

  defp qid(%{"identifier" => id}) when is_binary(id) do
    if Regex.match?(~r/\AQ[1-9][0-9]*\z/, id), do: id
  end

  defp qid(_), do: nil

  @doc "Read sections in document order, including nested headings and list items."
  def sections(payload) do
    payload["sections"]
    |> parts([])
    |> Enum.reverse()
    |> Enum.map(fn {title, lines} ->
      %{title: title, text: lines |> Enum.reverse() |> Enum.join("\n\n")}
    end)
  end

  defp parts(nil, acc), do: acc
  defp parts(nodes, acc) when is_list(nodes), do: Enum.reduce(nodes, acc, &part/2)
  defp parts(_, _), do: invalid!()

  defp part(%{} = node, acc) do
    acc = if node["type"] == "section", do: [{text(node["name"]), []} | acc], else: acc

    values =
      case node["values"] do
        nil -> []
        list when is_list(list) -> list
        _ -> invalid!()
      end

    acc =
      Enum.reduce([node["value"] | values], acc, fn value, current ->
        case text(value) do
          "" ->
            current

          line ->
            line = if node["type"] == "list_item", do: "• " <> line, else: line

            case current do
              [] -> [{"", [line]}]
              [{title, lines} | rest] -> [{title, [line | lines]} | rest]
            end
        end
      end)

    parts(node["has_parts"], acc)
  end

  defp part(_, _), do: invalid!()

  @doc "Present readable citation labels and preserve only absolute HTTP(S) links."
  def references(%{"references" => rows}) when is_list(rows) do
    for row when is_map(row) <- rows do
      meta = if is_map(row["metadata"]), do: row["metadata"], else: %{}
      url = web(meta["url"]) || web(row["url"])

      label =
        Enum.find_value([meta["title"], row["title"], row["value"], url, row["identifier"]], fn
          value when is_binary(value) -> if String.trim(value) != "", do: String.trim(value)
          _ -> nil
        end)

      %{label: label || "", url: url}
    end
  end

  def references(_), do: []

  defp web(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: s, host: h, userinfo: nil}}
      when s in ["http", "https"] and is_binary(h) and h != "" ->
        url

      _ ->
        nil
    end
  end

  defp web(_), do: nil

  defp text(nil), do: ""

  defp text(str) when is_binary(str) do
    if String.contains?(str, <<0>>), do: invalid!()
    String.trim(str)
  end

  defp text(_), do: invalid!()

  defp invalid!, do: raise(ArgumentError, "invalid enwiki Structured Contents article")
end
