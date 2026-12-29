defmodule Singularity.GitHub do
  @moduledoc """
  GitHub REST client on http_fetch. `fetch_repo/3` never raises; turning the
  JSON into project details is the pure `parse_repo/1`.
  """

  alias Singularity.Collector.HTTP, as: CollectorHTTP
  alias Singularity.GitHub.Quota
  alias Singularity.HttpClient

  @api "https://api.github.com"
  @per_page 100
  @readme_max_length 200_000

  @type details :: %{title: String.t() | nil, summary: String.t() | nil, attributes: map()}
  @type error ::
          :not_found
          | :invalid_response
          | {:rate_limited, pos_integer()}
          | {:http_status, pos_integer()}
          | {:transport, String.t()}

  @doc """
  `GET /repos/:owner/:repo`. Options: `:token` (sent as a bearer token when
  present) and `:now` (turns `x-ratelimit-reset` into a delay; defaults to now).
  """
  @spec fetch_repo(String.t(), String.t(), keyword()) :: {:ok, details()} | {:error, error()}
  def fetch_repo(owner, repo, opts \\ []) do
    url = "#{@api}/repos/#{encode(owner)}/#{encode(repo)}"

    with {:ok, %{} = json} <- get_json(url, "application/vnd.github+json", opts),
         do: {:ok, parse_repo(json)}
  end

  @doc """
  One page (100 per page, from 1) of `GET /users/:user/starred` with the star
  media type: each element has `starred_at` and the full `repo` object.
  Options as for `fetch_repo/3`.
  """
  @spec fetch_starred(String.t(), pos_integer(), keyword()) :: {:ok, [map()]} | {:error, error()}
  def fetch_starred(user, page, opts \\ []) when is_integer(page) and page > 0 do
    url = "#{@api}/users/#{encode(user)}/starred?per_page=#{@per_page}&page=#{page}"

    with {:ok, json} when is_list(json) <-
           get_json(url, "application/vnd.github.star+json", opts) do
      {:ok, json}
    else
      {:ok, _not_a_list} -> {:error, :invalid_response}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  The repository's README as raw Markdown (`GET /repos/:owner/:repo/readme`).
  `{:error, :not_found}` when it has none. Invalid UTF-8 is replaced; text
  beyond #{@readme_max_length} characters is cut. Options as for `fetch_repo/3`.
  """
  @spec fetch_readme(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, error()}
  def fetch_readme(owner, repo, opts \\ []) do
    url = "#{@api}/repos/#{encode(owner)}/#{encode(repo)}/readme"

    with {:ok, body} <- get(url, "application/vnd.github.raw+json", opts) do
      {:ok, body |> String.replace_invalid() |> String.slice(0, @readme_max_length)}
    end
  end

  @doc "Fetch one bounded, non-redirecting page from the fixed GitHub REST host."
  def collect_page("/" <> _ = path, now, validators, opts) do
    accept = Keyword.get(opts, :accept, "application/vnd.github+json")
    headers = [{"accept", accept}] ++ authorization(opts[:token])

    with :ok <- check_quota(now) do
      case CollectorHTTP.get(@api <> path, validators,
             now: now,
             headers: headers,
             adapter: adapter(),
             limit: 16 * 1024 * 1024,
             on_headers: fn fields -> record_quota({:ok, %{headers: fields}}) end
           ) do
        {:error, {:http_status, 404}} -> {:error, :not_found}
        result -> result
      end
    end
  end

  @doc "Page size of `fetch_starred/3`."
  def per_page, do: @per_page

  defp get_json(url, accept, opts) do
    with {:ok, body} <- get(url, accept, opts), do: decode(body)
  end

  defp get(url, accept, opts) do
    headers = [{"Accept", accept}, {"User-Agent", "Singularity"}] ++ authorization(opts[:token])
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with :ok <- check_quota(now) do
      url
      |> HttpClient.get_page(headers, adapter(), nil, 16 * 1024 * 1024)
      |> record_quota()
      |> handle(now)
    end
  end

  defp handle(response, now) do
    case response do
      {:ok, %{status: 200, body: body}} ->
        {:ok, body}

      {:ok, %{status: 404}} ->
        {:error, :not_found}

      {:ok, %{status: status, headers: response_headers}} when status in [403, 429] ->
        rate_limited(status, response_headers, now)

      {:ok, %{status: status}} ->
        {:error, {:http_status, status}}

      {:error, :too_large} ->
        {:error, :invalid_response}

      {:error, {:transport, _message}} = error ->
        error
    end
  end

  @doc "Pure: turns a `GET /repos/:owner/:repo` JSON object into project details."
  @spec parse_repo(map()) :: details()
  def parse_repo(json) when is_map(json) do
    %{
      title: json["full_name"],
      summary: blank_to_nil(json["description"]),
      attributes: %{
        "stars" => json["stargazers_count"],
        "forks" => json["forks_count"],
        "language" => json["language"],
        "topics" => topics(json["topics"]),
        "license" => license(json["license"]),
        "homepage" => blank_to_nil(json["homepage"]),
        "archived" => json["archived"] == true,
        "created_at" => json["created_at"],
        "pushed_at" => json["pushed_at"],
        "default_branch" => json["default_branch"]
      }
    }
  end

  defp decode(body) do
    case JSON.decode(body) do
      {:ok, json} when is_map(json) or is_list(json) -> {:ok, json}
      _other -> {:error, :invalid_response}
    end
  end

  defp rate_limited(status, headers, now) do
    case retry_after(headers) || until_reset(headers, now) do
      nil -> {:error, {:http_status, status}}
      seconds -> {:error, {:rate_limited, max(seconds, 1)}}
    end
  end

  defp retry_after(headers), do: headers |> HTTP.Headers.get("retry-after") |> to_integer()

  defp until_reset(headers, now) do
    with "0" <- HTTP.Headers.get(headers, "x-ratelimit-remaining"),
         reset when is_integer(reset) <-
           headers |> HTTP.Headers.get("x-ratelimit-reset") |> to_integer() do
      reset - DateTime.to_unix(now)
    else
      _no_reset -> nil
    end
  end

  defp to_integer(nil), do: nil

  defp to_integer(text) do
    case Integer.parse(String.trim(text)) do
      {value, ""} -> value
      _other -> nil
    end
  end

  defp topics(topics) when is_list(topics), do: Enum.filter(topics, &is_binary/1)
  defp topics(_topics), do: []

  defp license(%{"spdx_id" => id}) when is_binary(id) and id not in ["", "NOASSERTION"], do: id
  defp license(%{"name" => name}) when is_binary(name) and name != "", do: name
  defp license(_license), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(_value), do: nil

  defp authorization(token) when is_binary(token) and token != "",
    do: [{"Authorization", "Bearer " <> token}]

  defp authorization(_token), do: []

  defp encode(segment), do: URI.encode(segment, &URI.char_unreserved?/1)

  # The quota table (`Singularity.GitHub.Quota` by default; `nil` disables it, as in tests).
  defp quota,
    do: :singularity |> Application.get_env(__MODULE__, []) |> Keyword.get(:quota, Quota)

  defp check_quota(now) do
    case quota() do
      nil -> :ok
      table -> Quota.check(table, now)
    end
  end

  defp record_quota({:ok, %{headers: headers}} = response) do
    if table = quota(), do: Quota.record(table, headers)
    response
  end

  defp record_quota(response), do: response

  defp adapter, do: :singularity |> Application.get_env(__MODULE__, []) |> Keyword.get(:adapter)
end
