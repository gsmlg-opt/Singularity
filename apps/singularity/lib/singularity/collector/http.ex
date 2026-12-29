defmodule Singularity.Collector.HTTP do
  @moduledoc """
  Non-redirecting HTTP transport for collector-owned, validated destinations.
  Metadata pages are bounded. Large assets stream to a new local file.
  """

  alias HTTP.Headers
  alias Singularity.Collector.Page
  alias Singularity.HttpClient

  @max_page 16 * 1024 * 1024
  @max_retry 86_400
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
  @http_date ~r/\A[A-Za-z]{3}, (\d\d) ([A-Za-z]{3}) (\d{4}) (\d\d):(\d\d):(\d\d) GMT\z/
  @fields [
    {"etag", "etag", "if-none-match"},
    {"last_modified", "last-modified", "if-modified-since"}
  ]

  @doc """
  Request one metadata page, returning only the body and safe HTTP validators.
  Credentials never enter a page. Authenticated requests always refetch in full.
  """
  def get(url, validators, opts \\ []) do
    limit = Keyword.get(opts, :limit, 4 * 1024 * 1024)
    headers = headers(opts)

    private =
      Enum.any?(headers, fn {key, _} ->
        String.downcase(key) in ["authorization", "cookie", "private-token"]
      end)

    conditional = if private, do: [], else: conditions(validators)

    with true <- limit in 1..@max_page,
         {:ok, response} <-
           HttpClient.get_page(
             url,
             conditional ++ headers,
             opts[:adapter],
             opts[:connect_address],
             limit
           ) do
      if hook = opts[:on_headers], do: hook.(response.headers)

      case response.status do
        200 ->
          fields = if private, do: %{}, else: validators(response.headers)
          {:ok, %Page{body: response.body, validators: fields}}

        304 when conditional != [] ->
          :not_modified

        status ->
          error(status, response.headers, opts)
      end
    else
      false -> {:error, :invalid_limit}
      {:error, _} = error -> error
    end
  end

  @doc """
  Stream to a temporary sibling of an application-selected destination.
  The byte limit is required. An optional lowercase sha256 is verified
  before atomically linking the completed file without replacing a target.
  """
  def download(url, target, opts) do
    limit = opts[:limit]
    timeout = Keyword.get(opts, :timeout, 120_000)

    with true <- is_integer(limit) and limit > 0 and timeout in 1..3_600_000,
         tmp =
           Path.join(
             Path.dirname(target),
             ".download-" <> Base.url_encode64(:crypto.strong_rand_bytes(18))
           ),
         {:ok, file} <- File.open(tmp, [:write, :binary, :raw, :exclusive]) do
      try do
        result =
          try do
            with :ok <- File.chmod(tmp, 0o600),
                 {:ok, response} <-
                   HttpClient.download(
                     url,
                     headers(opts),
                     opts[:adapter],
                     opts[:connect_address],
                     file,
                     limit,
                     timeout
                   ),
                 :ok <- downloaded(response, opts),
                 :ok <- :file.sync(file) do
              {:ok, response.body}
            end
          after
            :file.close(file)
          end

        with {:ok, digest} <- result, :ok <- File.ln(tmp, target), do: {:ok, digest}
      after
        File.rm(tmp)
      end
    else
      false -> {:error, :invalid_limit}
      {:error, _} = error -> error
    end
  end

  defp downloaded(%{status: 200, body: %{sha256: sha}}, opts) do
    if opts[:sha256] in [nil, sha], do: :ok, else: {:error, :checksum_mismatch}
  end

  defp downloaded(response, opts), do: error(response.status, response.headers, opts)

  defp headers(opts) do
    defaults = [{"user-agent", "Singularity"}, {"accept-encoding", "identity"}]
    custom = Keyword.get(opts, :headers, [])
    Enum.uniq_by(custom ++ defaults, fn {name, _} -> String.downcase(name) end)
  end

  defp conditions(validators) do
    for {key, _, header} <- @fields, valid?(validators[key]), do: {header, validators[key]}
  end

  defp validators(headers) do
    for {key, header, _} <- @fields,
        value = Headers.get(headers, header),
        valid?(value),
        into: %{},
        do: {key, value}
  end

  defp valid?(s) when is_binary(s) and byte_size(s) in 1..1024,
    do: Regex.match?(~r/\A[ -~]+\z/, s)

  defp valid?(_), do: false

  defp error(status, headers, opts) when status in [403, 429, 503] do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    wait = retry_delay(Headers.get(headers, "retry-after"), now) || reset(headers, now)

    if wait,
      do: {:error, {:rate_limited, max(1, min(wait, @max_retry))}},
      else: {:error, {:http_status, status}}
  end

  defp error(status, _, _), do: {:error, {:http_status, status}}

  defp reset(headers, now) do
    with "0" <- Headers.get(headers, "x-ratelimit-remaining"),
         value when is_binary(value) and byte_size(value) <= 15 <-
           Headers.get(headers, "x-ratelimit-reset"),
         {unix, ""} <- Integer.parse(value) do
      unix - DateTime.to_unix(now)
    else
      _ -> nil
    end
  end

  defp retry_delay(value, now) when is_binary(value) and byte_size(value) <= 64 do
    value = String.trim(value)

    case Integer.parse(value) do
      {n, ""} when n >= 0 -> n
      _ -> date_delay(value, now)
    end
  end

  defp retry_delay(_, _), do: nil

  defp date_delay(value, now) do
    with [_, day, month, year, h, m, s] <- Regex.run(@http_date, value),
         index when is_integer(index) <- Enum.find_index(@months, &(&1 == month)),
         {:ok, date} <- Date.new(String.to_integer(year), index + 1, String.to_integer(day)),
         {:ok, time} <- Time.new(String.to_integer(h), String.to_integer(m), String.to_integer(s)),
         {:ok, retry} <- DateTime.new(date, time) do
      DateTime.diff(retry, now)
    else
      _ -> nil
    end
  end
end
