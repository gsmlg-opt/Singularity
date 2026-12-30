defmodule Singularity.Wikipedia.Reader do
  @moduledoc "Search and read articles from the currently published inventory."
  alias Singularity.Repo
  alias Singularity.Wikipedia.{Article, Client, Store}

  def status do
    snapshots = Store.generations()
    source = Repo.get_by(Singularity.Sources.Source, kind: "wikipedia")

    %{
      active: snapshots["active"],
      previous: snapshots["previous"],
      source_id: source && source.id,
      configured: Client.configured?()
    }
  end

  @from """
  FROM wikipedia_snapshots s
  JOIN wikipedia_members m ON m.snapshot_id=s.id
  JOIN wikipedia_articles a ON a.id=m.article_id
  WHERE s.state='active'
  """
  @summary "SELECT m.page_id, a.revision_id, a.title, a.abstract, a.qid "
  def articles(query, page) when is_binary(query) and page in 1..2_147_483_647 do
    query = query |> String.replace(<<0>>, "") |> String.trim() |> String.slice(0, 256)

    {clause, args} =
      if query == "" do
        {"ORDER BY m.page_id", []}
      else
        {"""
         AND (lower(a.title)=lower($2) OR
              (knowledge_search_lexemes($2) <> '{}' AND a.search_terms @> knowledge_search_lexemes($2)))
         ORDER BY (lower(a.title)=lower($2)) DESC, m.page_id
         """, [query]}
      end

    sql = @summary <> @from <> clause <> " LIMIT 31 OFFSET $1"
    {rows, extra} = Repo.query!(sql, [(page - 1) * 30 | args], log: false).rows |> Enum.split(30)
    {Enum.map(rows, &summary/1), extra != []}
  end

  def article!(id) when is_binary(id) and byte_size(id) <= 19 do
    case Integer.parse(id) do
      {n, ""} -> article!(n)
      _ -> missing!()
    end
  end

  def article!(id) when id in 1..9_223_372_036_854_775_807 do
    sql = @summary <> ", a.payload, a.body, s.version " <> @from <> " AND m.page_id=$1"

    case Repo.query!(sql, [id], log: false).rows do
      [[id, revision, title, abstract, qid, json, body, version]] ->
        payload = JSON.decode!(json)

        Map.merge(summary([id, revision, title, abstract, qid]), %{
          payload: payload,
          body: body,
          version: version,
          sections: Article.sections(payload),
          references: Article.references(payload)
        })

      [] ->
        missing!()
    end
  end

  def article!(_id), do: missing!()
  defp missing!, do: raise(Ecto.NoResultsError, queryable: "wikipedia_articles")

  defp summary([id, revision, title, abstract, qid]),
    do: %{page_id: id, revision_id: revision, title: title, abstract: abstract, qid: qid}
end
