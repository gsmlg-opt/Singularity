defmodule Singularity.Collectors.Forge.Transport do
  @moduledoc false
  alias Singularity.{GitHub, HttpClient, Settings}
  alias Singularity.Collector.HTTP, as: CollectorHTTP
  alias Singularity.Collector.Page
  alias Singularity.Collectors.Forge

  @gitlab "https://gitlab.com/api/v4"
  @query """
  query Discussions($owner: String!, $name: String!, $after: String) {
    repository(owner: $owner, name: $name) {
      discussions(first: 20, after: $after, orderBy: {field: CREATED_AT, direction: ASC}) {
        nodes { number title body createdAt updatedAt category { name } author { login } comments(first: 1) { totalCount } }
        pageInfo { hasNextPage endCursor }
      }
    }
    rateLimit { remaining resetAt }
  }
  """

  def request(provider, config, path, stage, cursor, validators, now, size) do
    page = Map.get(cursor, if(stage == "members", do: "listing", else: "page"), 1)

    with true <- page in 1..10_000,
         {:ok, token} <- access(config) do
      case provider do
        :github when stage == "discussions" and is_binary(token) ->
          discussions(path, token, cursor["after"], now)

        :github ->
          {url, media} = github(path, stage, page, size, config["access"])

          GitHub.collect_page(url, now, validators, token: token, accept: media)
          |> optional_file(stage)

        :gitlab ->
          url = @gitlab <> gitlab(encode(path), stage, page, size)
          adapter = Application.get_env(:singularity, Forge, [])[:adapter]

          CollectorHTTP.get(url, validators, adapter: adapter, now: now, limit: 16 * 1024 * 1024)
          |> optional_file(stage)
      end
    else
      false -> {:error, :invalid_cursor}
      {:error, _} = error -> error
    end
  end

  # Missing conventional files are ordinary. Do not suppress authorization
  # failures, transport failures or missing projects and API resources.
  defp optional_file({:error, e}, stage)
       when stage in ["readme", "changelog"] and e in [:not_found, {:http_status, 404}],
       do: {:ok, %Page{body: ""}}

  defp optional_file(result, _), do: result

  defp access(%{"access" => "authenticated"}) do
    case Settings.get_github_token() do
      token when is_binary(token) and token != "" -> {:ok, token}
      _ -> {:error, :github_token_required}
    end
  end

  defp access(_), do: {:ok, nil}

  defp github(path, stage, page, size, access) do
    query = "per_page=#{size}&page=#{page}"
    repo = "/repos/" <> path
    type = if access == "authenticated", do: "all", else: "public"

    url =
      case stage do
        "members" -> "/orgs/#{path}/repos?type=#{type}&sort=full_name&direction=asc&#{query}"
        "metadata" -> repo
        "readme" -> repo <> "/readme"
        "changelog" -> repo <> "/contents/CHANGELOG.md"
        "releases" -> repo <> "/releases?" <> query
        "issues" -> repo <> "/issues?state=all&sort=created&direction=asc&" <> query
      end

    media =
      if stage in ["readme", "changelog"],
        do: "application/vnd.github.raw+json",
        else: "application/vnd.github+json"

    {url, media}
  end

  defp gitlab(path, stage, page, size) do
    query = "per_page=#{size}&page=#{page}"
    repo = "/projects/" <> path

    case stage do
      "members" ->
        "/groups/#{path}/projects?visibility=public&with_shared=false&include_subgroups=true&order_by=id&sort=asc&#{query}"

      "metadata" ->
        repo

      "readme" ->
        repo <> "/repository/files/README.md/raw?ref=HEAD"

      "changelog" ->
        repo <> "/repository/files/CHANGELOG.md/raw?ref=HEAD"

      "releases" ->
        repo <> "/releases?" <> query

      "issues" ->
        repo <> "/issues?scope=all&state=all&order_by=created_at&sort=asc&" <> query
    end
  end

  defp encode(path), do: URI.encode(path, &URI.char_unreserved?/1)

  defp discussions(path, token, position, now) do
    [owner, name] = String.split(path, "/")
    variables = %{owner: owner, name: name, after: position}
    request = JSON.encode!(%{query: @query, variables: variables})
    adapter = Application.get_env(:singularity, GitHub, [])[:adapter]

    headers = [
      {"authorization", "Bearer " <> token},
      {"content-type", "application/json"},
      {"user-agent", "Singularity"},
      {"accept-encoding", "identity"}
    ]

    with {:ok, response} <-
           HttpClient.post("https://api.github.com/graphql", headers, request, adapter) do
      case response.status do
        200 ->
          check_graphql(response.body, now)

        n when n in [403, 429, 503] ->
          case HTTP.Headers.get(response.headers, "retry-after") do
            value when is_binary(value) ->
              case Integer.parse(value) do
                {seconds, ""} when seconds > 0 -> {:error, {:rate_limited, min(86_400, seconds)}}
                _ -> {:error, {:http_status, n}}
              end

            _ ->
              {:error, {:http_status, n}}
          end

        n ->
          {:error, {:http_status, n}}
      end
    end
  end

  defp check_graphql(body, now) do
    case JSON.decode(body) do
      {:ok, %{"errors" => [_ | _] = errors} = result} ->
        if Enum.any?(errors, &match?(%{"type" => "RATE_LIMITED"}, &1)) do
          delay =
            with value when is_binary(value) <- get_in(result, ["data", "rateLimit", "resetAt"]),
                 {:ok, at, _} <- DateTime.from_iso8601(value) do
              DateTime.diff(at, now) |> max(1) |> min(86_400)
            else
              _ -> 60
            end

          {:error, {:rate_limited, delay}}
        else
          {:error, :discussion_query_failed}
        end

      {:ok, %{"data" => _}} ->
        {:ok, %Page{body: body}}

      _ ->
        {:error, :invalid_response}
    end
  end
end
