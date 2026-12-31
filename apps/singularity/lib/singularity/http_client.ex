defmodule Singularity.HttpClient do
  @moduledoc """
  Shared http_fetch boundary. Existing repository calls use get/3. External
  pages and embeddings use non-redirecting requests with bounded response
  bodies. Callers pass the adapter from their
  application config (`nil` in production, `{HTTP.Test, name}` in tests).
  """

  @timeout 15_000

  @type response :: %{status: pos_integer(), headers: HTTP.Headers.t(), body: binary()}

  @spec get(String.t(), [{String.t(), String.t()}], module() | {module(), term()} | nil) ::
          {:ok, response()} | {:error, {:transport, String.t()}}
  def get(url, headers, adapter) do
    url
    |> HTTP.fetch(headers: headers, adapter: adapter, timeout: @timeout)
    # The fetch gives its worker up to one more second to report its own timeout.
    |> HTTP.Promise.await(@timeout + 2_000)
    |> read()
  catch
    # HTTP.Promise.await/2 exits the caller when the request process crashes.
    :exit, reason -> {:error, {:transport, "request exited: " <> inspect(reason)}}
  end

  @doc "Fetch a feed or article without redirecting away from the validated target."
  def get_page(url, headers, adapter, address, limit \\ 4 * 1024 * 1024) do
    bounded(url, headers, adapter, @timeout, limit, connect_address: address)
  end

  @doc "Inspect object headers without following redirects or consuming a response body."
  def head(url, headers, adapter) do
    bounded(url, headers, adapter, @timeout, 0, method: :head, decode_body: false)
  end

  @doc """
  Stream exact entity bytes only after the caller verifies status and headers.
  The destination can be an open file or a chunk consumer returning
  `:ok` or `{:error, reason}`. A chunk is acknowledged only after the
  consumer finishes, so parallel requests apply backpressure independently.
  """
  def download_checked(url, headers, adapter, address, destination, limit, verify) do
    options = [
      connect_address: address,
      telemetry: false,
      decode_body: false,
      connect_timeout: @timeout,
      read_idle_timeout: 120_000,
      response_stream_idle_timeout: 120_000
    ]

    sink =
      if is_function(destination, 1),
        do: {destination, 0},
        else: {destination, :crypto.hash_init(:sha256), 0}

    bounded(url, headers, adapter, :timer.hours(24), limit, options, {:checked, sink, verify})
  end

  @doc "Stream bytes to an open binary file. The caller owns the file and publishes only a completed download."
  def download(url, headers, adapter, address, file, limit, timeout) do
    sink = {file, :crypto.hash_init(:sha256), 0}
    bounded(url, headers, adapter, timeout, limit, [connect_address: address], sink)
  end

  @doc "POST a serialized body and never forward the request to a redirect target."
  def post(url, headers, body, adapter, timeout \\ @timeout) do
    bounded(url, headers, adapter, timeout, 2 * 1024 * 1024, method: :post, body: body)
  end

  defp bounded(url, headers, adapter, timeout, limit, options, sink \\ []) do
    deadline = System.monotonic_time(:millisecond) + timeout

    options =
      options ++
        [
          headers: headers,
          adapter: adapter,
          timeout: timeout,
          stream_response: true,
          redirect: :manual
        ]

    case HTTP.fetch(url, options) |> HTTP.Promise.await(timeout + 1_000) do
      %HTTP.Response{} = response ->
        with {:ok, body} <- bounded_body(response, limit, deadline, sink) do
          {:ok, %{status: response.status, headers: response.headers, body: body}}
        end

      {:error, reason} ->
        {:error, {:transport, describe(reason)}}
    end
  rescue
    _error -> {:error, {:transport, "request failed"}}
  catch
    :exit, _reason -> {:error, {:transport, "request exited"}}
  end

  defp bounded_body(response, limit, deadline, {:checked, sink, verify}) do
    case verify.(response.status, response.headers) do
      :ok when response.status in [200, 206] ->
        read_body(response, limit, deadline, sink)

      error ->
        if stream = HTTP.Response.stream_pid(response), do: HTTP.Stream.stop(stream, :cancelled)
        if error == :ok, do: {:error, :unexpected_status}, else: error
    end
  end

  # Error responses and 304s are interpreted from status and headers. They
  # must not write bytes to a destination file, even if a server sends a body.
  defp bounded_body(%{status: status} = response, _, _, _) when status != 200 do
    if stream = HTTP.Response.stream_pid(response), do: HTTP.Stream.stop(stream, :cancelled)
    {:ok, ""}
  end

  defp bounded_body(response, limit, deadline, sink),
    do: read_body(response, limit, deadline, sink)

  defp read_body(response, limit, deadline, sink) do
    case HTTP.Response.stream_pid(response) do
      nil ->
        body = response.body || ""

        if byte_size(body) <= limit do
          with {:ok, next} <- consume(sink, body), do: finish(next)
        else
          {:error, :too_large}
        end

      stream ->
        monitor = Process.monitor(stream)

        try do
          send(stream, {:read_chunk, self(), :ack})
          receive_body(stream, monitor, limit, deadline, sink)
        after
          Process.demonitor(monitor, [:flush])
        end
    end
  end

  # The http_fetch acknowledgement protocol keeps the producer paused until
  # the consumer has checked each chunk against the remaining byte budget.
  defp receive_body(stream, monitor, remaining, deadline, sink) do
    case deadline - System.monotonic_time(:millisecond) do
      ms when ms <= 0 ->
        timeout(stream)

      ms ->
        receive do
          {:stream_chunk, ^stream, chunk, ack} ->
            deliver(stream, monitor, remaining, deadline, sink, chunk, ack)

          {:stream_chunk, ^stream, chunk} ->
            deliver(stream, monitor, remaining, deadline, sink, chunk, nil)

          {:stream_trailers, ^stream, _headers} ->
            receive_body(stream, monitor, remaining, deadline, sink)

          {:stream_end, ^stream} ->
            finish(sink)

          {:stream_error, ^stream, reason} ->
            {:error, {:transport, describe(reason)}}

          {:DOWN, ^monitor, :process, ^stream, _reason} ->
            {:error, {:transport, "stream closed"}}
        after
          ms -> timeout(stream)
        end
    end
  end

  defp timeout(stream) do
    HTTP.Stream.stop(stream, :timeout)
    {:error, {:transport, "timeout"}}
  end

  defp deliver(stream, monitor, remaining, deadline, sink, chunk, ack) do
    with true <- byte_size(chunk) <= remaining,
         {:ok, next} <- consume(sink, chunk) do
      if ack, do: send(stream, {:stream_chunk_ack, ack})
      receive_body(stream, monitor, remaining - byte_size(chunk), deadline, next)
    else
      false ->
        HTTP.Stream.stop(stream, :too_large)
        {:error, :too_large}

      {:error, _} = error ->
        HTTP.Stream.stop(stream, :write_failed)
        error
    end
  end

  defp consume({write, size}, chunk) when is_function(write, 1) do
    with :ok <- write.(chunk), do: {:ok, {write, size + byte_size(chunk)}}
  end

  defp consume({file, hash, size}, chunk) do
    with :ok <- :file.write(file, chunk) do
      {:ok, {file, :crypto.hash_update(hash, chunk), size + byte_size(chunk)}}
    end
  end

  defp consume(chunks, chunk), do: {:ok, [chunk | chunks]}

  defp finish({write, size}) when is_function(write, 1), do: {:ok, %{size: size}}

  defp finish({_file, hash, size}) do
    {:ok, %{sha256: Base.encode16(:crypto.hash_final(hash), case: :lower), size: size}}
  end

  defp finish(chunks), do: {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

  # HTTP.Response.text/1 raises when a streamed body fails part way.
  defp read(%HTTP.Response{} = response) do
    {:ok,
     %{status: response.status, headers: response.headers, body: HTTP.Response.text(response)}}
  rescue
    exception -> {:error, {:transport, Exception.message(exception)}}
  end

  defp read({:error, reason}), do: {:error, {:transport, describe(reason)}}

  defp describe(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp describe(_reason), do: "request failed"
end
