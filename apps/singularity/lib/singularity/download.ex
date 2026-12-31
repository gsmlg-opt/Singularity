defmodule Singularity.Download do
  @moduledoc """
  Stream an immutable remote object to a single staging file. The caller must
  serialize access to the target. Reuse each resolved address until its expiry. Check disk
  space before resolving. The resolved function receives inclusive byte offsets and a sink.
  It must verify the response identity and range before calling the sink.

  The caller owns the raw file and acknowledges each positional write. At most
  one transport chunk per worker can be outstanding. Progress callbacks run
  in the caller and can return {:error, :paused} or {:error, :cancelled}.
  """
  alias Singularity.Download.Checkpoint

  @part_size 128 * 1024 * 1024
  @poll_ms 1000
  @max_parts 65_536

  def fetch(target, %{version: version, size: size, etag: etag} = object, resolve, opts \\ [])
      when is_binary(target) and is_binary(version) and is_binary(etag) and
             is_integer(size) and size > 0 and is_function(resolve, 0) do
    config = %{
      chunk: Keyword.get(opts, :chunk_size, @part_size),
      workers: Keyword.get(opts, :concurrency, 4),
      retries: Keyword.get(opts, :max_retries, 2),
      interval: Keyword.get(opts, :request_interval_ms, 0),
      limit: Keyword.get(opts, :limit_bps, 0),
      group: Keyword.get(opts, :group_ranges, false),
      ttl: Keyword.get(opts, :address_ttl_ms, :infinity),
      progress: Keyword.get(opts, :progress, fn _ -> :ok end),
      disk_free: Keyword.get(opts, :disk_free, &disk_free/1)
    }

    if valid?(config, size) do
      result =
        Checkpoint.open(target, object, config.chunk, config.progress, fn storage, parts ->
          start(storage, parts, target, resolve, config)
        end)

      case result do
        {:error, :cancelled} ->
          with :ok <- discard(target), do: result

        _ ->
          result
      end
    else
      {:error, :invalid_download_options}
    end
  end

  @doc "Remove only the partial file and its checkpoints, under the target's writer lock."
  defdelegate discard(target), to: Checkpoint

  defp valid?(c, size) do
    c.workers in 1..16 and c.retries in 0..10 and c.interval in 0..60_000 and
      is_integer(c.chunk) and c.chunk > 0 and div(size - 1, c.chunk) < @max_parts and
      is_integer(c.limit) and c.limit >= 0 and is_boolean(c.group) and
      (c.ttl == :infinity or (is_integer(c.ttl) and c.ttl > 0))
  end

  defp start(storage, parts, target, resolve, config) do
    size = storage.size
    total = div(size - 1, config.chunk) + 1
    missing = for i <- 0..(total - 1), not match?(%{done: true}, parts[i]), do: i
    pending = ranges(missing, parts, config)
    restored = Enum.sum(for {_, p} <- parts, do: p.bytes)
    now = now()

    state = %{
      storage: storage,
      config: config,
      parts: parts,
      pending: pending,
      active: %{},
      completed: total - length(missing),
      count: total,
      bytes: restored,
      restored: restored,
      started: now,
      last_report: now,
      next_request: now,
      next_write: System.monotonic_time(:microsecond),
      token: make_ref()
    }

    with :ok <- report(state),
         :ok <- space(config.disk_free, target, size - restored),
         :ok <- transfer(state, resolve),
         do: Checkpoint.publish(storage, target)
  end

  # A single long HTTP response can deliver many checkpoint-sized parts.
  # Split at holes and partial prefixes so we never fetch verified bytes.
  defp ranges(missing, _, %{group: false}), do: Enum.map(missing, &{&1, &1, 0})

  defp ranges(missing, parts, %{workers: workers}) do
    count = length(missing)

    missing
    |> Enum.with_index()
    |> Enum.chunk_by(fn {_, pos} -> div(pos * workers, count) end)
    |> Enum.flat_map(fn group ->
      Enum.reduce(group, [], fn {index, _}, acc ->
        case acc do
          [{start, last, 0} | rest] when index == last + 1 and not is_map_key(parts, index) ->
            [{start, index, 0} | rest]

          _ ->
            [{index, index, 0} | acc]
        end
      end)
      |> Enum.reverse()
    end)
  end

  defp space(_, _, 0), do: :ok

  defp space(check, target, needed) do
    case check.(Path.dirname(Path.expand(target))) do
      {:ok, free} when is_integer(free) and free >= needed -> :ok
      {:ok, _} -> {:error, :insufficient_disk_space}
      _ -> {:error, :disk_space_unknown}
    end
  end

  # POSIX df reports the actual mounted filesystem and unprivileged free space.
  defp disk_free(dir) do
    with exe when is_binary(exe) <- System.find_executable("df"),
         {result, 0} <-
           System.cmd(exe, ["-Pk", dir], env: [{"LC_ALL", "C"}], stderr_to_stdout: true),
         [_, available] <- Regex.run(~r/\s\d+\s+\d+\s+(\d+)\s+\d+%\s+/, result) do
      {:ok, String.to_integer(available) * 1024}
    else
      _ -> :error
    end
  rescue
    ErlangError -> :error
  end

  defp transfer(%{pending: []}, _), do: :ok

  defp transfer(state, resolve) do
    with {:ok, supervisor} <- Task.Supervisor.start_link() do
      try do
        loop(
          Map.merge(state, %{
            resolve: resolve,
            fetch: nil,
            generation: 0,
            expires: nil,
            supervisor: supervisor,
            started: now()
          })
        )
      after
        Supervisor.stop(supervisor)
      end
    end
  end

  defp loop(%{pending: [], active: active} = state) when map_size(active) == 0 do
    if state.bytes == state.storage.size and state.completed == state.count,
      do: report(state),
      else: {:error, :download_incomplete}
  end

  defp loop(state) do
    now = now()

    cond do
      now - state.last_report >= @poll_ms ->
        case report(state) do
          :ok -> loop(%{state | last_report: now})
          error -> stop(state, error)
        end

      ready?(state) and now >= state.next_request ->
        case address(state) do
          {:ok, updated} -> loop(dispatch(updated))
          error -> stop(state, error)
        end

      true ->
        wait = state.last_report + @poll_ms - now
        wait = if ready?(state), do: min(wait, state.next_request - now), else: wait
        receive_event(state, wait)
    end
  end

  defp ready?(state), do: state.pending != [] and map_size(state.active) < state.config.workers

  # An open stream can continue after its URL expires. Only new requests
  # need a refresh, shared by every worker that was using the same generation.
  defp address(state) do
    if state.fetch && (state.expires == :infinity or now() < state.expires) do
      {:ok, state}
    else
      with {:ok, fetch} <- state.resolve.() do
        expires = if state.config.ttl == :infinity, do: :infinity, else: now() + state.config.ttl
        {:ok, %{state | fetch: fetch, expires: expires, generation: state.generation + 1}}
      end
    end
  end

  defp dispatch(%{pending: [{i, final, attempt} | rest]} = state) do
    parts = Map.put_new_lazy(state.parts, i, &Checkpoint.empty/0)
    start = i * state.config.chunk
    first = start + parts[i].bytes
    last = min((final + 1) * state.config.chunk, state.storage.size) - 1
    owner = self()
    %{token: token, fetch: fetch} = state

    task =
      Task.Supervisor.async_nolink(
        state.supervisor,
        fn ->
          ref =
            receive do
              {^token, :start, ref} -> ref
            end

          write = fn chunk ->
            send(owner, {token, :data, ref, chunk})

            receive do
              {^token, :ack} -> :ok
            end
          end

          fetch.(first, last, write)
        end,
        shutdown: :brutal_kill
      )

    send(task.pid, {token, :start, task.ref})
    work = %{index: i, attempt: attempt, task: task, last: last, generation: state.generation}

    %{
      state
      | parts: parts,
        pending: rest,
        active: Map.put(state.active, task.ref, work),
        next_request: now() + state.config.interval
    }
  end

  defp receive_event(%{token: token, active: active} = state, wait) do
    receive do
      {^token, :data, ref, chunk} when is_map_key(active, ref) ->
        write(state, ref, chunk)

      {ref, result} when is_map_key(active, ref) ->
        Process.demonitor(ref, [:flush])
        returned(state, ref, result)

      {:DOWN, ref, :process, _, _} when is_map_key(active, ref) ->
        returned(state, ref, {:error, :download_failed})
    after
      wait -> loop(state)
    end
  end

  defp write(state, ref, chunk) do
    work = state.active[ref]
    offset = work.index * state.config.chunk + state.parts[work.index].bytes

    with true <- offset + byte_size(chunk) <= work.last + 1,
         {:ok, paced} <- pace(state, byte_size(chunk)),
         :ok <- :file.pwrite(state.storage.file, offset, chunk),
         {:ok, updated} <- record(paced, ref, chunk) do
      send(work.task.pid, {state.token, :ack})
      loop(updated)
    else
      false -> stop(state, {:error, :too_large})
      error -> stop(state, error)
    end
  end

  defp record(state, ref, data) do
    %{index: i, last: last} = work = state.active[ref]
    prefix = state.parts[i]
    n = min(byte_size(data), state.config.chunk - prefix.bytes)
    <<piece::binary-size(^n), rest::binary>> = data
    part = Checkpoint.append(prefix, piece)
    state = %{state | bytes: state.bytes + n}

    if part.bytes == state.config.chunk and (i + 1) * state.config.chunk <= last do
      parts =
        state.parts |> Map.put(i, Checkpoint.complete(part)) |> Map.put(i + 1, Checkpoint.empty())

      active = Map.put(state.active, ref, %{work | index: i + 1})
      # Cap metadata rewrites on very small chunks. The normal 128 MiB
      # setting syncs every part, including for the largest supported object.
      interval = div(state.count + 2047, 2048)
      flush = rem(state.completed + 1, interval) == 0

      with :ok <- if(flush, do: Checkpoint.save(state.storage, parts), else: :ok) do
        next = %{state | parts: parts, completed: state.completed + 1, active: active}
        if rest == "", do: {:ok, next}, else: record(next, ref, rest)
      end
    else
      {:ok, %{state | parts: Map.put(state.parts, i, part)}}
    end
  end

  # All workers share one monotonic byte budget. Keep polling controls even
  # while a single large chunk is waiting for a low bandwidth limit.
  defp pace(%{config: %{limit: 0}} = state, _), do: {:ok, state}

  defp pace(state, bytes) do
    now = System.monotonic_time(:microsecond)
    due = max(now - 1000, state.next_write) + div(bytes * 1_000_000, state.config.limit)
    wait_for_budget(%{state | next_write: due})
  end

  defp wait_for_budget(state) do
    delay = div(state.next_write - System.monotonic_time(:microsecond), 1000)

    cond do
      delay <= 0 ->
        {:ok, state}

      now() - state.last_report >= @poll_ms ->
        with :ok <- report(state), do: wait_for_budget(%{state | last_report: now()})

      true ->
        Process.sleep(min(delay, 200))
        wait_for_budget(state)
    end
  end

  defp returned(state, ref, result) do
    {%{index: i, attempt: attempt, last: last, generation: generation}, active} =
      Map.pop!(state.active, ref)

    state = %{state | active: active}
    prefix = state.parts[i]
    full = prefix.bytes == last + 1 - i * state.config.chunk

    if result == :ok and full do
      parts = Map.put(state.parts, i, Checkpoint.complete(prefix))

      with :ok <- Checkpoint.save(state.storage, parts) do
        loop(%{state | parts: parts, completed: state.completed + 1})
      end
    else
      error = if result == :ok, do: {:error, :download_incomplete}, else: result

      state =
        if full do
          %{state | parts: Map.delete(state.parts, i), bytes: state.bytes - prefix.bytes}
        else
          state
        end

      expired = error == {:error, :address_expired}

      state =
        if expired and state.generation == generation, do: %{state | fetch: nil}, else: state

      error = if expired, do: {:error, :download_failed}, else: error

      if error in [{:error, :download_incomplete}, {:error, :download_failed}] and
           attempt < state.config.retries do
        loop(%{
          state
          | pending: [{i, div(last, state.config.chunk), attempt + 1} | state.pending]
        })
      else
        stop(state, error)
      end
    end
  end

  defp stop(state, error) do
    for {_, work} <- state.active, do: Task.shutdown(work.task, :brutal_kill)
    with :ok <- Checkpoint.save(state.storage, state.parts), do: error
  end

  defp report(state) do
    speed = div((state.bytes - state.restored) * 1000, max(1, now() - state.started))
    remaining = state.storage.size - state.bytes

    state.config.progress.(%{
      bytes: state.bytes,
      total: state.storage.size,
      completed_parts: state.completed,
      total_parts: state.count,
      bytes_per_second: speed,
      eta_seconds: if(speed > 0, do: div(remaining + speed - 1, speed))
    })
  end

  defp now, do: System.monotonic_time(:millisecond)
end
