defmodule Singularity.Collectors.Forge.Entries do
  @moduledoc "Translate forge responses into canonical projects and independently searchable references."
  alias Singularity.Collector.Entry
  alias Singularity.GitHub

  def path(:github, row), do: row["full_name"]
  def path(:gitlab, row), do: row["path_with_namespace"]

  def project(provider, path, row, config) do
    if allowed?(provider, row, config) do
      attrs =
        attributes(provider, path)
        |> Map.merge(details(provider, row))
        |> Map.put("collector_access", config["access"] || "public")

      description = text(row["description"])

      {:ok,
       %Entry{
         item_kind: "software_project",
         external_id: attrs["repository"],
         title: path,
         url: base(provider, path),
         summary: description,
         item_attributes: attrs,
         published_at: date(attrs["created_at"]),
         details: %{title: path, summary: description, attributes: attrs},
         observation_attributes: Map.take(attrs, ["stars", "forks", "pushed_at"]),
         raw: Map.take(attrs, ["provider", "repository"])
       }}
    else
      :error
    end
  end

  defp allowed?(:github, _, %{"access" => "authenticated"}), do: true

  defp allowed?(:github, row, _),
    do: row["private"] == false and row["visibility"] in [nil, "public"]

  defp allowed?(:gitlab, row, _), do: row["visibility"] == "public"

  defp details(:github, row) do
    row
    |> GitHub.parse_repo()
    |> Map.fetch!(:attributes)
    |> Map.new(fn
      {"topics", value} -> {"topics", strings(value)}
      {"archived", value} -> {"archived", value == true}
      {key, value} when key in ["stars", "forks"] -> {key, integer(value)}
      {key, value} -> {key, text(value)}
    end)
  end

  defp details(:gitlab, row) do
    %{
      "stars" => integer(row["star_count"]),
      "forks" => integer(row["forks_count"]),
      "archived" => row["archived"] == true,
      "default_branch" => text(row["default_branch"]),
      "topics" => strings(row["topics"]),
      "created_at" => text(row["created_at"]),
      "pushed_at" => text(row["last_activity_at"])
    }
  end

  def children(provider, path, stage, body, _) when stage in ["readme", "changelog"] do
    with true <- String.valid?(body) and not String.contains?(body, <<0>>),
         false <- String.trim(body) == "" do
      filename = if stage == "readme", do: "README.md", else: "CHANGELOG.md"

      link =
        case {provider, stage} do
          {:github, "readme"} -> "#readme"
          {:github, _} -> "/blob/HEAD/" <> filename
          {:gitlab, _} -> "/-/blob/HEAD/" <> filename
        end

      name = if provider == :github and stage == "readme", do: "README", else: filename

      entry =
        child(provider, path, "file", stage, link, "#{path} · #{name}", body, %{
          "filename" => name
        })

      {:ok, [entry], 0, nil}
    else
      _ -> {:ok, [], if(body == "", do: 0, else: 1), nil}
    end
  end

  def children(:github, path, "discussions", body, _) do
    with {:ok, %{"data" => %{"repository" => %{"discussions" => connection}}} = response} <-
           JSON.decode(body),
         true <- response["errors"] in [nil, []],
         %{"nodes" => nodes, "pageInfo" => info} when is_list(nodes) and length(nodes) <= 20 <-
           connection,
         {:ok, continuation} <- discussion_next(info) do
      parse_rows(nodes, continuation, &discussion(&1, path))
    else
      _ -> {:error, :invalid_response}
    end
  end

  def children(provider, path, stage, body, size) when stage in ["issues", "releases"] do
    with {:ok, rows} when is_list(rows) and length(rows) <= size <- JSON.decode(body) do
      continuation = if length(rows) == size, do: :next
      parse_rows(rows, continuation, &artifact(provider, path, stage, &1))
    else
      _ -> {:error, :invalid_response}
    end
  end

  defp discussion_next(%{"hasNextPage" => false}), do: {:ok, nil}

  defp discussion_next(%{"hasNextPage" => true, "endCursor" => value})
       when is_binary(value) and byte_size(value) in 1..1024, do: {:ok, {:after, value}}

  defp discussion_next(_), do: :error

  defp parse_rows(rows, continuation, parser) do
    {entries, skipped} =
      Enum.reduce(rows, {[], 0}, fn row, {entries, skipped} ->
        case parser.(row) do
          %Entry{} = entry -> {[entry | entries], skipped}
          :ignored -> {entries, skipped}
          :error -> {entries, skipped + 1}
        end
      end)

    {:ok, Enum.reverse(entries), skipped, continuation}
  end

  # The GitHub issues endpoint also returns pull requests. They do not
  # represent an issue and must still count for REST pagination.
  defp artifact(:github, _, "issues", %{"pull_request" => _}), do: :ignored
  defp artifact(:gitlab, _, "issues", %{"confidential" => true}), do: :ignored

  defp artifact(provider, path, "issues", row) when is_map(row) do
    with number when is_integer(number) and number > 0 <-
           if(provider == :github, do: row["number"], else: row["iid"]),
         title when is_binary(title) <- text(row["title"]) do
      {body, link, author, comments} =
        case provider do
          :github ->
            {row["body"], "/issues/", field(row["user"], "login"), row["comments"]}

          :gitlab ->
            {row["description"], "/-/issues/", field(row["author"], "username"),
             row["user_notes_count"]}
        end

      attrs = %{
        "number" => number,
        "author" => author,
        "state" => text(row["state"]),
        "comments" => integer(comments),
        "labels" => labels(row["labels"]),
        "published_at" => text(row["created_at"]),
        "updated_at" => text(row["updated_at"])
      }

      child(provider, path, "issue", number, link <> to_string(number), title, body, attrs)
    else
      _ -> :error
    end
  end

  defp artifact(provider, path, "releases", row) when is_map(row) do
    with tag when is_binary(tag) and tag not in [".", ".."] <- text(row["tag_name"]) do
      {body, link, author, published} =
        case provider do
          :github ->
            {row["body"], "/releases/tag/", field(row["author"], "login"), row["published_at"]}

          :gitlab ->
            {row["description"], "/-/releases/", field(row["author"], "username"),
             row["released_at"]}
        end

      attrs = %{
        "tag" => tag,
        "author" => author,
        "draft" => row["draft"] == true,
        "prerelease" => row["prerelease"] == true,
        "published_at" => text(published),
        "updated_at" => text(row["updated_at"])
      }

      child(
        provider,
        path,
        "release",
        tag,
        link <> URI.encode(tag, &URI.char_unreserved?/1),
        text(row["name"]) || "#{path} · #{tag}",
        body,
        attrs
      )
    else
      _ -> :error
    end
  end

  defp artifact(_, _, _, _), do: :error

  defp discussion(%{"number" => number} = row, path) when is_integer(number) and number > 0 do
    if title = text(row["title"]) do
      attrs = %{
        "number" => number,
        "author" => field(row["author"], "login"),
        "category" => field(row["category"], "name"),
        "comments" => field(row["comments"], "totalCount"),
        "published_at" => text(row["createdAt"]),
        "updated_at" => text(row["updatedAt"])
      }

      child(
        :github,
        path,
        "discussion",
        number,
        "/discussions/#{number}",
        title,
        row["body"],
        attrs
      )
    else
      :error
    end
  end

  defp discussion(_, _), do: :error

  defp child(provider, path, kind, id, suffix, title, body, fields)
       when is_binary(body) or is_nil(body) do
    attrs =
      attributes(provider, path) |> Map.merge(fields) |> Map.reject(fn {_, v} -> is_nil(v) end)

    body = String.replace(body || "", <<0>>, "")

    %Entry{
      item_kind: "software_" <> kind,
      external_id: external_id(provider, path, kind, id),
      title: title,
      url: base(provider, path) <> suffix,
      published_at: date(attrs["published_at"]),
      item_attributes: attrs,
      content: body,
      observation_attributes: Map.take(attrs, ~w(state comments updated_at)),
      raw: Map.take(attrs, ~w(repository number tag filename))
    }
  end

  defp child(_, _, _, _, _, _, _, _), do: :error

  defp attributes(provider, path) do
    %{
      "provider" => Atom.to_string(provider),
      "path" => path,
      "repository" => "#{provider}.com/#{String.downcase(path)}"
    }
  end

  defp base(provider, path), do: "https://#{provider}.com/#{path}"

  defp external_id(provider, path, kind, id) do
    # Preserve case for tags, normalize the repository, and respect the
    # existing varchar(255) limit even for deeply nested group names.
    key = "#{provider}:#{String.downcase(path)}:#{kind}:#{id}"

    if byte_size(key) <= 255 do
      key
    else
      digest = :crypto.hash(:sha256, key) |> Base.encode16(case: :lower)
      "#{provider}:#{kind}:#{digest}"
    end
  end

  defp date(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, date, _} -> DateTime.truncate(date, :second)
      _ -> nil
    end
  end

  defp date(_), do: nil

  defp labels(values) when is_list(values),
    do: Enum.map(values, fn row -> if is_map(row), do: row["name"], else: row end) |> strings()

  defp labels(_), do: []

  defp field(row, "totalCount") when is_map(row), do: integer(row["totalCount"])
  defp field(row, key) when is_map(row), do: text(row[key])
  defp field(_, _), do: nil
  defp strings(values) when is_list(values), do: for(x <- values, s = text(x), do: s)
  defp strings(_), do: []
  defp integer(value) when is_integer(value), do: value
  defp integer(_), do: nil

  defp text(value) when is_binary(value) do
    case value |> String.replace(<<0>>, "") |> String.trim() do
      "" -> nil
      s -> s
    end
  end

  defp text(_), do: nil
end
