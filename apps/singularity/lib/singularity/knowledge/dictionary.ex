defmodule Singularity.Knowledge.Dictionary do
  @moduledoc """
  Longest-match segmentation and bounded, bidirectional technical synonyms.
  Always retain the original query. Never throw away non-dictionary terms.
  """
  @defaults %{
    "大语言模型" => ["LLM", "large language model"],
    "向量数据库" => ["vector database"],
    "检索增强生成" => ["RAG", "retrieval augmented generation"],
    "全文检索" => ["full text search"],
    "分布式系统" => ["distributed systems"],
    "数据库" => ["database"],
    "网络协议" => ["network protocol"],
    "虚拟机" => ["virtual machine"]
  }

  def variants(query) do
    user = Application.get_env(:singularity, __MODULE__, %{})

    pairs =
      for {term, synonyms} <- Map.merge(@defaults, user),
          is_list(synonyms),
          is_binary(term),
          byte_size(term) in 1..128 do
        alternatives = [
          term | Enum.filter(synonyms, &(is_binary(&1) and byte_size(&1) in 1..128))
        ]

        {term, Enum.take(alternatives, 8)}
      end

    groups =
      for {_key, names} <- pairs, name <- names, into: %{}, do: {String.downcase(name), names}

    normalized = String.downcase(query)
    # Prevent a Latin initialism such as RAG from matching inside storage.
    dictionary =
      groups
      |> Map.keys()
      |> Enum.filter(&Regex.match?(~r/^\p{Han}/u, &1))
      |> Enum.sort_by(&byte_size/1, :desc)

    tokens =
      if Map.has_key?(groups, normalized),
        do: [normalized],
        else: segment(normalized, dictionary, [], "")

    swapped =
      for {word, i} <- Enum.with_index(tokens),
          alt <- Map.get(groups, word, []),
          String.downcase(alt) != word,
          do: tokens |> List.replace_at(i, alt) |> Enum.join(" ")

    translated =
      Enum.map_join(tokens, " ", fn word ->
        Enum.find(Map.get(groups, word, []), word, &(String.downcase(&1) != word))
      end)

    [String.replace(query, "/", " "), Enum.join(tokens, " "), translated | swapped]
    |> Enum.map(&String.trim/1)
    |> Enum.reject(
      &(&1 == "" or String.downcase(query) == String.downcase(&1) or byte_size(&1) > 1024)
    )
    |> Enum.uniq_by(&String.downcase/1)
    |> Enum.take(8)
  end

  defp segment("", _, acc, pending), do: Enum.reverse(flush(pending, acc))

  defp segment(text, dictionary, acc, pending) do
    case Enum.find(dictionary, &String.starts_with?(text, &1)) do
      nil ->
        {char, rest} = String.next_codepoint(text)
        segment(rest, dictionary, acc, pending <> char)

      word ->
        rest = binary_part(text, byte_size(word), byte_size(text) - byte_size(word))
        segment(rest, dictionary, [word | flush(pending, acc)], "")
    end
  end

  defp flush(s, acc), do: Enum.reverse(String.split(s), acc)
end
