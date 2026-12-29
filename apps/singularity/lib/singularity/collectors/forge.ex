defmodule Singularity.Collectors.Forge do
  @moduledoc """
  Shared discovery and pagination. Every request belongs to one queue turn.
  A directory page stores a bounded list of validated member paths and selected
  stages. No credential, URL from upstream, or source body enters the cursor.
  """

  alias Singularity.Collector.Result
  alias Singularity.Collectors.Forge.{Entries, Transport}

  @directory [:organization, :group]
  @fields %{
    repo: "Repository (owner/repo)",
    organization: "Organization",
    project: "Project (group/project)",
    group: "Group or subgroup"
  }
  @batch 20
  @pagesize 100

  def queue(:github), do: :github_api
  def queue(:gitlab), do: :gitlab_api

  def fields(provider, field) do
    base = [
      %{
        name: field,
        label: Map.fetch!(@fields, field),
        type: :string,
        required: true,
        options: []
      },
      %{
        name: :scope,
        label: "Collection scope",
        type: :select,
        required: true,
        options: scopes(provider, field)
      }
    ]

    if provider == :github do
      base ++
        [
          %{
            name: :access,
            label: "GitHub access",
            type: :select,
            required: true,
            options: ~w(public authenticated)
          }
        ]
    else
      base
    end
  end

  defp scopes(provider, field) do
    first = if field in @directory, do: ~w(metadata all), else: ~w(all metadata)
    first ++ ~w(files releases issues) ++ if(provider == :github, do: ["discussions"], else: [])
  end

  def validate(provider, field, config) do
    key = Atom.to_string(field)
    choices = scopes(provider, field)
    scope = Map.get(config, "scope", hd(choices))
    access = Map.get(config, "access", "public")
    value = if is_binary(config[key]), do: String.trim(config[key]), else: ""

    cond do
      not valid?(field, value) ->
        {:error, [{field, "must be a valid path without a URL or query"}]}

      scope not in choices ->
        {:error, [scope: "is not supported"]}

      access not in ~w(public authenticated) or (provider == :gitlab and access != "public") ->
        {:error, [access: "is not supported"]}

      scope == "discussions" and access != "authenticated" ->
        {:error, [access: "must be authenticated for discussions"]}

      true ->
        result = %{key => value, "scope" => scope}
        {:ok, if(provider == :github, do: Map.put(result, "access", access), else: result)}
    end
  end

  defp valid?(:organization, name), do: Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9-]{0,38}\z/, name)

  defp valid?(:repo, path) do
    case String.split(path, "/") do
      [owner, repo] ->
        valid?(:organization, owner) and repo not in [".", ".."] and
          Regex.match?(~r/\A[A-Za-z0-9._-]{1,100}\z/, repo)

      _ ->
        false
    end
  end

  defp valid?(kind, path) when kind in [:project, :group] do
    segments = String.split(path, "/")

    byte_size(path) <= 240 and (kind == :group or length(segments) > 1) and
      Enum.all?(segments, &Regex.match?(~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]*\z/, &1))
  end

  defp belongs?(provider, field, root, path) when is_binary(path) do
    key = if provider == :github, do: :repo, else: :project

    valid?(key, path) and
      if field in @directory do
        String.starts_with?(String.downcase(path), String.downcase(root) <> "/")
      else
        String.downcase(path) == String.downcase(root)
      end
  end

  defp belongs?(_, _, _, _), do: false

  def fetch(provider, field, config, now, cursor, validators) do
    with {:ok, normalized} <- validate(provider, field, config) do
      root = normalized[Atom.to_string(field)]

      case cursor do
        %{"work" => [[path, [stage | _]] | _]} ->
          if belongs?(provider, field, root, path) and stage in stages(normalized, %{}) do
            Transport.request(
              provider,
              normalized,
              path,
              stage,
              cursor,
              validators,
              now,
              @pagesize
            )
          else
            {:error, :invalid_cursor}
          end

        _ ->
          stage = if field in @directory, do: "members", else: "metadata"
          Transport.request(provider, normalized, root, stage, cursor, validators, now, @batch)
      end
    end
  end

  def parse(provider, field, config, now, cursor, body) do
    with {:ok, normalized} <- validate(provider, field, config),
         {:ok, entries, skipped, next} <- decode(provider, field, normalized, cursor, body) do
      period = now |> DateTime.to_date() |> Date.to_iso8601()
      {:ok, %Result{entries: entries, skipped: skipped, period: period}, next}
    end
  end

  defp decode(provider, _field, _config, %{"work" => [[path, [stage | _]] | _]} = cursor, body) do
    with {:ok, entries, skipped, continuation} <-
           Entries.children(provider, path, stage, body, @pagesize) do
      next =
        case continuation do
          :next -> Map.update(cursor, "page", 2, &(&1 + 1))
          {:after, value} -> Map.put(cursor, "after", value)
          nil -> advance(cursor)
        end

      {:ok, entries, skipped, next}
    end
  end

  defp decode(provider, field, config, cursor, body) do
    with {:ok, rows} <- projects(field, body) do
      root = config[Atom.to_string(field)]

      members =
        for row <- rows,
            is_map(row),
            path = Entries.path(provider, row),
            belongs?(provider, field, root, path),
            {:ok, entry} <- [Entries.project(provider, path, row, config)] do
          {entry, path, stages(config, row)}
        end

      if members == [] and field not in @directory do
        {:error, :invalid_repository}
      else
        list_page =
          if field in @directory and length(rows) == @batch,
            do: Map.get(cursor, "listing", 1) + 1

        work = for {_, path, [_ | _] = tasks} <- members, do: [path, tasks]
        entries = Enum.map(members, &elem(&1, 0))
        {:ok, entries, length(rows) - length(entries), pending(work, list_page)}
      end
    end
  end

  defp projects(field, body) do
    case JSON.decode(body) do
      {:ok, list} when field in @directory and is_list(list) and length(list) <= @batch ->
        {:ok, list}

      {:ok, row} when field not in @directory and is_map(row) ->
        {:ok, [row]}

      _ ->
        {:error, :invalid_response}
    end
  end

  defp stages(config, row) do
    scope = config["scope"]

    features = [
      {scope in ~w(files all), "readme"},
      {scope in ~w(files all), "changelog"},
      {scope in ~w(releases all), "releases"},
      {scope in ~w(issues all) and row["has_issues"] != false and row["issues_enabled"] != false,
       "issues"},
      {scope in ~w(discussions all) and config["access"] == "authenticated" and
         row["has_discussions"] != false, "discussions"}
    ]

    for {true, stage} <- features, do: stage
  end

  defp advance(%{"work" => [[path, [_ | rest]] | others]} = cursor) do
    work = if rest == [], do: others, else: [[path, rest] | others]
    pending(work, cursor["listing"])
  end

  defp pending([], nil), do: nil
  defp pending([], listing), do: %{"listing" => listing}
  defp pending(work, listing), do: %{"work" => work, "listing" => listing}
end
