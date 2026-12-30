defmodule Singularity.Wikipedia.Client do
  @moduledoc """
  Fixed English Wikipedia Structured Contents endpoint. A worker obtains one
  session, checks the manifest and requests a fresh signed URL per attempt.
  Neither credentials nor signed URLs are included in errors or checkpoints.
  """

  alias HTTP.Headers
  alias Singularity.HttpClient
  alias Singularity.Knowledge.WebContent

  @dataset "enwiki_namespace_0"
  @info "https://api.enterprise.wikimedia.com/v2/snapshots/structured-contents/" <> @dataset
  @download @info <> "/download"
  @login "https://auth.enterprise.wikimedia.com/v1/login"
  @headers [
    {"user-agent", "Singularity (+https://github.com/gsmlg-opt/Singularity)"},
    {"accept-encoding", "identity"}
  ]
  @max_bytes 256 * 1024 * 1024 * 1024

  def configured? do
    present?(env("ACCESS_TOKEN")) or
      (present?(env("USERNAME")) and present?(env("PASSWORD")))
  end

  def session do
    cond do
      present?(env("ACCESS_TOKEN")) -> token(env("ACCESS_TOKEN"))
      configured?() -> login(String.downcase(env("USERNAME")), env("PASSWORD"))
      true -> {:error, :wikipedia_not_configured}
    end
  end

  defp env(key), do: System.get_env("WIKIMEDIA_ENTERPRISE_" <> key)
  defp present?(s), do: is_binary(s) and String.trim(s) != ""

  defp login(user, password) do
    headers = [{"content-type", "application/json"} | @headers]
    body = JSON.encode!(%{username: user, password: password})

    with {:ok, raw} <- request(fn -> HttpClient.post(@login, headers, body, adapter()) end, 200),
         {:ok, %{"access_token" => value}} <- JSON.decode(raw.body) do
      token(value)
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :wikipedia_unauthorized}
    end
  end

  defp token(raw) when is_binary(raw) do
    if Regex.match?(~r/\A[!-~]{1,16384}\z/, raw),
      do: {:ok, raw},
      else: {:error, :wikipedia_unauthorized}
  end

  defp token(_), do: {:error, :wikipedia_unauthorized}
  defp auth(access), do: [{"authorization", "Bearer " <> access} | @headers]

  def info do
    with {:ok, access} <- session(), do: info(access)
  end

  def info(access) do
    with {:ok, response} <-
           request(
             fn -> HttpClient.get_page(@info, auth(access), adapter(), nil, 65_536) end,
             200
           ) do
      parse_info(response.body)
    end
  end

  @doc false
  def parse_info(body) do
    with {:ok,
          %{
            "identifier" => @dataset,
            "version" => version,
            "date_modified" => modified,
            "record_count" => count
          } = data} <- JSON.decode(body),
         true <-
           is_binary(version) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/, version),
         true <- is_binary(modified),
         {:ok, _, _} <- DateTime.from_iso8601(modified),
         true <- is_integer(count) and count > 0,
         true <- consistent?(data, "is_part_of", "enwiki"),
         true <- consistent?(data, "in_language", "en"),
         true <- consistent?(data, "namespace", 0) do
      {:ok, %{version: version, date_modified: modified, record_count: count}}
    else
      _ -> {:error, :invalid_snapshot_info}
    end
  end

  defp consistent?(manifest, field, expected) do
    not Map.has_key?(manifest, field) or match?(%{"identifier" => ^expected}, manifest[field])
  end

  def download(manifest, target) do
    with {:ok, access} <- session(), do: download(manifest, target, access)
  end

  def download(manifest, target, access) do
    # Snapshot Info's version and the storage ETag are distinct opaque values.
    # Bracket HEAD with the caller's manifest and a second metadata check. The
    # actual transfer must then match the HEAD identity before writing a byte.
    with {:ok, head} <-
           request(fn -> HttpClient.head(@download, auth(access), adapter()) end, 200),
         {:ok, bytes, etag} <- identity(head.headers),
         {:ok, ^manifest} <- info(access),
         {:ok, size} <- file_size(target) do
      cond do
        is_nil(size) -> stage(target, manifest.version, bytes, etag, access)
        size == bytes -> :ok
        true -> {:error, :existing_snapshot_mismatch}
      end
    else
      {:ok, _} -> {:error, :snapshot_rotated}
      {:error, _} = error -> error
    end
  end

  defp identity(headers) do
    with [tag] <- Headers.get_all(headers, "etag"),
         true <- Regex.match?(~r/\A"[^"\x00-\x20\x7f]{1,256}"\z/, tag),
         [length] when byte_size(length) <= 12 <- Headers.get_all(headers, "content-length"),
         {size, ""} when size in 1..@max_bytes <- Integer.parse(length) do
      {:ok, size, tag}
    else
      _ -> {:error, :invalid_snapshot_headers}
    end
  end

  # Only the content identity is persisted. An interrupted reset must never
  # leave a valid new checkpoint next to bytes from an earlier download.
  defp stage(target, version, bytes, etag, access) do
    part = target <> ".part"
    meta = part <> ".meta"
    marker = :crypto.hash(:sha256, JSON.encode!([version, bytes, etag]))

    with {:ok, offset} <- checkpoint(part, meta, marker, bytes),
         :ok <- transfer(part, offset, bytes, etag, access),
         :ok <- File.rename(part, target) do
      File.rm(meta)
      :ok
    end
  end

  defp file_size(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, links: 1, size: size}} -> {:ok, size}
      {:error, :enoent} -> {:ok, nil}
      _ -> {:error, :invalid_snapshot_file}
    end
  end

  defp checkpoint(part, meta, marker, bytes) do
    with {:ok, size} <- file_size(part),
         {:ok, length} <- file_size(meta) do
      # A full-size .part may have failed before the HTTP end-of-stream or
      # fsync. Only a cleanly completed transfer can be promoted.
      if is_integer(size) and size < bytes and length == byte_size(marker) and
           File.read(meta) == {:ok, marker} do
        {:ok, size}
      else
        with :ok <- remove(part),
             :ok <- remove(meta),
             :ok <- File.write(meta, marker, [:exclusive, :sync]) do
          {:ok, 0}
        end
      end
    end
  end

  defp remove(path) do
    case File.rm(path) do
      {:error, :enoent} -> :ok
      other -> other
    end
  end

  defp transfer(part, offset, bytes, etag, access) do
    with {:ok, redirect} <-
           request(fn -> HttpClient.get_page(@download, auth(access), adapter(), nil, 0) end, 307),
         {:ok, url, address} <- destination(redirect.headers),
         {:ok, file} <- File.open(part, [:raw, :append, :binary]) do
      try do
        headers =
          if offset > 0,
            do: [{"range", "bytes=#{offset}-"}, {"if-range", etag} | @headers],
            else: @headers

        remaining = bytes - offset
        verify = &check_transfer(&1, &2, offset, bytes, etag)

        with :ok <- File.chmod(part, 0o600),
             {:ok, ^offset} <- :file.position(file, :eof),
             {:ok, %{body: %{size: ^remaining}}} <-
               HttpClient.download_checked(
                 url,
                 headers,
                 adapter(),
                 address,
                 file,
                 remaining,
                 verify
               ),
             :ok <- :file.sync(file) do
          :ok
        else
          {:error, reason} when is_atom(reason) -> {:error, reason}
          _ -> {:error, :download_incomplete}
        end
      after
        :file.close(file)
      end
    end
  end

  defp check_transfer(status, headers, offset, bytes, etag) do
    expected = "bytes #{offset}-#{bytes - 1}/#{bytes}"
    lengths = Headers.get_all(headers, "content-length")
    ranges = Headers.get_all(headers, "content-range")

    cond do
      status not in [200, 206] -> {:error, :download_failed}
      Headers.get_all(headers, "etag") != [etag] -> {:error, :snapshot_rotated}
      lengths not in [[], [Integer.to_string(bytes - offset)]] -> {:error, :invalid_range}
      offset == 0 and status == 200 and ranges == [] -> :ok
      offset > 0 and status == 206 and ranges == [expected] -> :ok
      true -> {:error, :invalid_range}
    end
  end

  # Trust one signed redirect from the fixed Enterprise endpoint. Resolve and
  # pin a public address, retain TLS hostname verification and never send the
  # API authorization header to the object store.
  defp destination(headers) do
    with [url] <- Headers.get_all(headers, "location"),
         {:ok, ^url} <- WebContent.normalize(url),
         %URI{scheme: "https", port: 443, host: host, query: query}
         when is_binary(query) and query != "" <- URI.parse(url),
         {:ok, address} <- public_address(host) do
      {:ok, url, address}
    else
      _ -> {:error, :unsafe_download_url}
    end
  end

  defp public_address(host) do
    case adapter() do
      {HTTP.Test, _} ->
        {:ok, nil}

      _ ->
        with {:ok, list} <- :inet.getaddrs(String.to_charlist(host), :inet),
             addr when is_tuple(addr) <- Enum.find(list, &WebContent.public_address?/1),
             do: {:ok, addr}
    end
  end

  defp request(fetch, expected) do
    # One worker can issue login, manifest, HEAD and download requests in one
    # queue turn. Keep the same minimum spacing inside that turn.
    Process.sleep(Keyword.get(options(), :delay_ms, 2_000))

    case fetch.() do
      {:ok, %{status: ^expected} = response} -> {:ok, response}
      {:ok, %{status: n}} when n in [401, 403] -> {:error, :wikipedia_unauthorized}
      {:ok, %{status: 429}} -> {:error, :wikipedia_rate_limited}
      _ -> {:error, :wikipedia_transport}
    end
  end

  defp options, do: Application.get_env(:singularity, __MODULE__, [])
  defp adapter, do: options()[:adapter]
end
