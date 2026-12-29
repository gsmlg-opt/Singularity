defmodule Singularity.Knowledge.Reader do
  @moduledoc "Read-only, bounded projections for agent tools. Never serialize entire Ecto schemas."
  alias Singularity.{Knowledge, Repo}
  alias Singularity.Knowledge.Item

  @sections ~w(content instruction readme summary title)a
  @max_id 9_223_372_036_854_775_807

  def search(%{"q" => q} = args) when is_binary(q) and byte_size(q) <= 1024 do
    with true <- valid_keys?(args, ~w(q page limit mode)),
         true <- String.valid?(q) and not String.contains?(q, <<0>>),
         query = String.trim(q),
         true <- query != "" and String.length(query) <= 256,
         {:ok, page} <- number(Map.get(args, "page", 1), 1..10_000),
         {:ok, limit} <- number(Map.get(args, "limit", 10), 1..30),
         mode when mode in ["lexical", "hybrid"] <- Map.get(args, "mode", "hybrid") do
      {items, more} =
        Knowledge.search_items(
          query,
          page,
          limit,
          if(mode == "lexical", do: :lexical, else: :hybrid)
        )

      {:ok, %{results: Enum.map(items, &description/1), page: page, more: more}}
    else
      _ -> {:error, :invalid_arguments}
    end
  end

  def search(_), do: {:error, :invalid_arguments}

  def read(%{"id" => id} = args) do
    with true <- valid_keys?(args, ~w(id section offset limit sha256 revision)),
         {:ok, id} <- number(id, 1..@max_id),
         {:ok, offset} <- number(Map.get(args, "offset", 0), 0..100_000_000),
         {:ok, limit} <- number(Map.get(args, "limit", 2000), 1..8000),
         section when section in ~w(auto content instruction readme summary title) <-
           Map.get(args, "section", "auto"),
         true <- valid_digest?(args["sha256"]),
         {:ok, revision} <- requested_revision(args["revision"]),
         %Item{} = current <- Repo.get(Item, id),
         %Item{} = item <- Knowledge.History.snapshot(current, revision) do
      available = Enum.filter(@sections, &(Map.get(item, &1) not in [nil, ""]))
      field = Enum.find(available, &(section == "auto" or Atom.to_string(&1) == section))
      excerpt(item, field, available, offset, limit, args["sha256"])
    else
      nil -> {:error, :not_found}
      _ -> {:error, :invalid_arguments}
    end
  end

  def read(_), do: {:error, :invalid_arguments}

  defp requested_revision(nil), do: {:ok, nil}
  defp requested_revision(value), do: number(value, 1..@max_id)

  defp excerpt(_, nil, _, _, _, _), do: {:error, :section_not_found}

  defp excerpt(item, field, available, offset, limit, expected) do
    data = Map.fetch!(item, field)
    hash = :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
    sample = String.slice(data, offset, limit + 1)

    cond do
      expected && expected != hash ->
        {:error, :citation_changed}

      sample == "" ->
        {:error, :offset_out_of_range}

      true ->
        {text, rest} = String.split_at(sample, limit)
        size = String.length(text)

        citation = %{
          id: item.id,
          section: field,
          offset: offset,
          limit: size,
          sha256: hash,
          revision: item.revision
        }

        {:ok,
         Map.merge(description(item), %{
           text: text,
           sections: available,
           citation: citation,
           next_offset: if(rest != "", do: offset + size)
         })}
    end
  end

  defp description(item) do
    %{
      id: item.id,
      kind: item.kind,
      revision: item.revision,
      title: String.slice(item.title, 0, 512),
      summary: String.slice(item.summary || "", 0, 500),
      source: source(item),
      metadata: Map.take(item.attributes, ~w(author isbn number))
    }
    |> with_passage(item.passage)
  end

  defp with_passage(description, nil), do: description
  defp with_passage(description, passage), do: Map.put(description, :passage, passage)

  # Preserve case, scheme and non-default ports on web repositories.
  # A git remote may contain login data and need not have a public web URL.
  defp source(%{kind: "software_project", external_id: key, url: url}) do
    case URI.new(url || "") do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil} = uri}
      when scheme in ["http", "https"] and is_binary(host) ->
        URI.to_string(%{uri | query: nil, fragment: nil})

      _ ->
        key
    end
  end

  defp source(%{url: url}) when is_binary(url), do: url
  defp source(_item), do: nil

  defp valid_keys?(args, keys), do: Enum.all?(Map.keys(args), &(&1 in keys))
  defp valid_digest?(nil), do: true
  defp valid_digest?(value), do: is_binary(value) and Regex.match?(~r/\A[a-f0-9]{64}\z/, value)

  defp number(value, range) when is_integer(value),
    do: if(value in range, do: {:ok, value}, else: :error)

  defp number(value, range) when is_binary(value) and byte_size(value) <= 19 do
    case Integer.parse(value) do
      {n, ""} -> number(n, range)
      _ -> :error
    end
  end

  defp number(_, _), do: :error
end
