defmodule Singularity.Knowledge.Software do
  @moduledoc "Read-only projections for collected packages and repository records."

  import Ecto.Query
  alias Singularity.Knowledge.{Address, Item}
  alias Singularity.Repo

  @kinds ~w(software_package software_release software_issue software_discussion software_file)
  @page_size 30

  def software_items(query, kind, page) when is_binary(query),
    do: software_items(%{q: query, provider: ""}, kind, page)

  def software_items(%{q: term, provider: provider}, kind, page) when page in 1..2_147_483_647 do
    records = records()
    records = if kind in @kinds, do: where(records, [i], i.kind == ^kind), else: records

    records =
      if provider in [nil, ""],
        do: records,
        else:
          where(
            records,
            [i],
            fragment(
              "coalesce(?->>'registry', ?->>'provider') = ?",
              i.attributes,
              i.attributes,
              ^provider
            )
          )

    {rows, extra} =
      records
      |> filter(term)
      |> order_by([i], desc: i.first_seen_at, desc: i.id)
      |> select([i], struct(i, [:id, :kind, :title, :summary, :first_seen_at]))
      |> select_merge([i], %{
        attributes: fragment("? - 'versions'::text - 'dependencies'::text", i.attributes)
      })
      |> offset(^((page - 1) * @page_size))
      |> limit(^(@page_size + 1))
      |> Repo.all()
      |> Enum.split(@page_size)

    {rows, extra != []}
  end

  defp records, do: where(Item, [i], i.kind in @kinds)

  defp filter(query, term) when term in [nil, ""], do: query

  defp filter(query, term) do
    pattern = "%" <> String.replace(term, ~r/[\\%_]/, fn c -> "\\" <> c end) <> "%"

    where(
      query,
      [i],
      ilike(i.title, ^pattern) or ilike(i.summary, ^pattern) or ilike(i.external_id, ^pattern) or
        fragment("?->>'repository' ILIKE ?", i.attributes, ^pattern)
    )
  end

  def software_item!(id) do
    item = Repo.get!(records(), parse_id(id))

    %{
      item: item,
      project: project(item.attributes["repository"]),
      dependencies: dependencies(item)
    }
  end

  defp parse_id(id) when is_integer(id) and id in 1..9_223_372_036_854_775_807, do: id

  defp parse_id(id) when is_binary(id) and byte_size(id) <= 19 do
    case Integer.parse(id) do
      {value, ""} -> parse_id(value)
      _ -> 0
    end
  end

  defp parse_id(_), do: 0

  defp project(repository) do
    case Address.normalize(repository) do
      {:ok, %{external_id: key}} ->
        Repo.one(
          from i in Item,
            where: i.kind == "software_project" and i.external_id == ^key,
            select: %{id: i.id, title: i.title}
        )

      _ ->
        nil
    end
  end

  defp dependencies(%Item{
         kind: "software_package",
         attributes: %{"registry" => registry, "dependencies" => deps}
       })
       when is_binary(registry) and is_map(deps) and map_size(deps) > 0 do
    rows =
      for {name, requirement} <- Enum.sort(deps), is_binary(name) and is_binary(requirement) do
        key =
          if registry == "pypi",
            do: name |> String.downcase() |> String.replace(~r/[-_.]+/, "-"),
            else: name

        {name, requirement, registry <> ":" <> key}
      end

    ids = Enum.map(rows, &elem(&1, 2))

    links =
      Repo.all(
        from i in Item,
          where: i.kind == "software_package" and i.external_id in ^ids,
          select: {i.external_id, i.id}
      )
      |> Map.new()

    Enum.map(rows, fn {name, requirement, key} ->
      %{name: name, requirement: requirement, id: links[key]}
    end)
  end

  defp dependencies(_), do: []
end
