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
  def get_page(url, headers, adapter, address) do
    bounded(url, headers, adapter, @timeout, 4 * 1024 * 1024, connect_address: address)
  end

  @doc "POST a serialized body and never forward the request to a redirect target."
  def post(url, headers, body, adapter, timeout \\ @timeout) do
    bounded(url, headers, adapter, timeout, 2 * 1024 * 1024, method: :post, body: body)
  end

  defp bounded(url, headers, adapter, timeout, limit, options) do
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
        with {:ok, body} <- bounded_body(response, limit, deadline) do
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

  defp bounded_body(response, limit, deadline) do
    case HTTP.Response.stream_pid(response) do
      nil ->
        body = response.body || ""
        if byte_size(body) <= limit, do: {:ok, body}, else: {:error, :too_large}

      stream ->
        monitor = Process.monitor(stream)

        try do
          send(stream, {:read_chunk, self(), :ack})
          receive_body(stream, monitor, limit, deadline, [])
        after
          Process.demonitor(monitor, [:flush])
        end
    end
  end

  # The http_fetch acknowledgement protocol keeps the producer paused until
  # the consumer has checked each chunk against the remaining byte budget.
  defp receive_body(stream, monitor, remaining, deadline, chunks) do
    receive do
      {:stream_chunk, ^stream, chunk, ack} when byte_size(chunk) <= remaining ->
        send(stream, {:stream_chunk_ack, ack})
        receive_body(stream, monitor, remaining - byte_size(chunk), deadline, [chunk | chunks])

      {:stream_chunk, ^stream, _chunk, _ack} ->
        HTTP.Stream.stop(stream, :too_large)
        {:error, :too_large}

      {:stream_chunk, ^stream, chunk} when byte_size(chunk) <= remaining ->
        receive_body(stream, monitor, remaining - byte_size(chunk), deadline, [chunk | chunks])

      {:stream_chunk, ^stream, _chunk} ->
        HTTP.Stream.stop(stream, :too_large)
        {:error, :too_large}

      {:stream_trailers, ^stream, _headers} ->
        receive_body(stream, monitor, remaining, deadline, chunks)

      {:stream_end, ^stream} ->
        {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

      {:stream_error, ^stream, reason} ->
        {:error, {:transport, describe(reason)}}

      {:DOWN, ^monitor, :process, ^stream, _reason} ->
        {:error, {:transport, "stream closed"}}
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        HTTP.Stream.stop(stream, :timeout)
        {:error, {:transport, "timeout"}}
    end
  end

  # HTTP.Response.text/1 raises when a streamed body fails part way.
  defp read(%HTTP.Response{} = response) do
    {:ok,
     %{status: response.status, headers: response.headers, body: HTTP.Response.text(response)}}
  rescue
    exception -> {:error, {:transport, Exception.message(exception)}}
  end

  defp read({:error, reason}), do: {:error, {:transport, describe(reason)}}

  defp describe(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp describe(reason), do: inspect(reason)
end
