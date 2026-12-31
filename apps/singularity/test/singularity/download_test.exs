defmodule Singularity.DownloadTest do
  use ExUnit.Case, async: true

  alias Singularity.Download

  @moduletag :tmp_dir
  @data "abcdefghijkl"
  @object %{size: byte_size(@data), version: "v1", etag: ~s("test-1")}
  @opts [chunk_size: 4, concurrency: 1, max_retries: 0, request_interval_ms: 0]

  setup %{tmp_dir: dir}, do: %{target: Path.join(dir, "bundle")}

  defp download(target, fetch, opts \\ []) do
    Download.fetch(target, @object, fn -> {:ok, fetch} end, Keyword.merge(@opts, opts))
  end

  defp copy(first, last, write), do: write.(binary_part(@data, first, last - first + 1))

  defp resume(target, expected) do
    owner = self()

    assert :ok =
             download(target, fn first, last, write ->
               send(owner, {:range, first, last})
               copy(first, last, write)
             end)

    for {first, last} <- expected, do: assert_received({:range, ^first, ^last})
    refute_received {:range, _, _}
    assert File.read!(target) == @data
    refute File.exists?(target <> ".part")
    refute File.exists?(target <> ".part.meta")
  end

  test "a slow first request does not block later positional writes", %{target: target} do
    owner = self()

    fetch = fn first, last, write ->
      send(owner, {:ready, first, self()})

      receive do
        :continue -> copy(first, last, write)
      after
        10_000 -> {:error, :stalled}
      end
    end

    task = Task.async(fn -> download(target, fetch, concurrency: 2) end)
    assert_receive {:ready, 0, slow}, 5_000
    assert_receive {:ready, 4, fast}, 5_000
    assert slow != fast
    refute_received {:ready, 8, _}

    send(fast, :continue)
    assert_receive {:ready, 8, next}, 5_000
    assert binary_part(File.read!(target <> ".part"), 4, 4) == "efgh"
    refute File.exists?(target)
    send(next, :continue)
    send(slow, :continue)
    assert :ok = Task.await(task, 5_000)
    assert File.read!(target) == @data
  end

  test "an interruption preserves complete parts and a verified prefix", %{target: target} do
    fetch = fn
      0, 3, write ->
        write.("abcd")

      4, 7, write ->
        :ok = write.("ef")
        {:error, :download_incomplete}
    end

    assert {:error, :download_incomplete} = download(target, fetch)
    refute File.exists?(target)
    resume(target, [{6, 7}, {8, 11}])
  end

  test "a same-size edit on disk invalidates only the affected range", %{target: target} do
    fetch = fn
      8, _, _ -> {:error, :download_incomplete}
      first, last, write -> copy(first, last, write)
    end

    assert {:error, :download_incomplete} = download(target, fetch)
    part = target <> ".part"
    assert :ok = File.open!(part, [:raw, :binary, :read, :write], &:file.pwrite(&1, 0, "XXXX"))
    resume(target, [{0, 3}, {8, 11}])
  end

  test "a legacy sequential download upgrades without refetching its prefix", %{target: target} do
    marker = :crypto.hash(:sha256, JSON.encode!([@object.version, @object.size, @object.etag]))
    File.write!(target <> ".part", "abcdef")
    File.write!(target <> ".part.meta", marker)
    resume(target, [{6, 7}, {8, 11}])
  end

  test "a transient failure retries only its own range", %{target: target} do
    attempts = :atomics.new(3, [])

    fetch = fn first, last, write ->
      attempt = :atomics.add_get(attempts, div(first, 4) + 1, 1)

      if first == 4 and attempt == 1,
        do: {:error, :download_incomplete},
        else: copy(first, last, write)
    end

    assert :ok = download(target, fetch, concurrency: 2, max_retries: 2)
    assert Enum.map(1..3, &:atomics.get(attempts, &1)) == [1, 2, 1]
    assert File.read!(target) == @data
  end

  test "protocol errors stop immediately even with retries enabled", %{target: target} do
    owner = self()

    fetch = fn first, last, _ ->
      send(owner, {:attempt, first, last})
      {:error, :invalid_range}
    end

    assert {:error, :invalid_range} = download(target, fetch, max_retries: 2)
    assert_received {:attempt, 0, 3}
    refute_received {:attempt, _, _}
    refute File.exists?(target)
  end

  test "checks disk space before requesting a signed URL", %{target: target} do
    dir = Path.dirname(target)
    opts = Keyword.put(@opts, :disk_free, fn ^dir -> {:ok, 1} end)
    owner = self()

    resolve = fn ->
      send(owner, :resolve)
      {:ok, &copy/3}
    end

    assert {:error, :insufficient_disk_space} = Download.fetch(target, @object, resolve, opts)
    refute_received :resolve
    refute File.exists?(target)
  end

  test "a long response can span checkpoints and retry from inside a part", %{target: target} do
    owner = self()

    fetch = fn
      0, 11, write ->
        :ok = write.("abcde")
        :ok = write.("fghi")
        send(owner, :received)
        {:error, :download_incomplete}

      9, 11, write ->
        send(owner, :continued)
        :ok = write.("jkl")
    end

    assert :ok = download(target, fetch, group_ranges: true, max_retries: 1)
    assert_received :received
    assert_received :continued
    assert File.read!(target) == @data
  end

  test "coalesced streams stop before a verified hole and do not refetch it", %{target: target} do
    owner = self()

    assert {:error, :download_incomplete} =
             download(target, fn
               8, _, _ -> {:error, :download_incomplete}
               f, l, w -> copy(f, l, w)
             end)

    File.open!(target <> ".part", [:raw, :binary, :read, :write], &:file.pwrite(&1, 0, "bad"))

    assert :ok =
             download(
               target,
               fn f, l, w ->
                 send(owner, {:requested, f, l})
                 copy(f, l, w)
               end,
               group_ranges: true
             )

    assert_received {:requested, 0, 3}
    assert_received {:requested, 8, 11}
    refute_received {:requested, _, _}
    assert File.read!(target) == @data
  end

  test "an expired address is renewed and only unfinished bytes are retried", %{target: target} do
    resolves = :atomics.new(1, [])

    resolver = fn ->
      case :atomics.add_get(resolves, 1, 1) do
        1 ->
          {:ok,
           fn
             0, 3, write -> write.("abcd")
             4, 7, _ -> {:error, :address_expired}
           end}

        2 ->
          {:ok, fn f, l, w when f >= 4 -> copy(f, l, w) end}
      end
    end

    assert :ok = Download.fetch(target, @object, resolver, Keyword.put(@opts, :max_retries, 1))
    assert :atomics.get(resolves, 1) == 2
    assert File.read!(target) == @data
  end

  test "later requests refresh a stale address before use", %{target: target} do
    resolves = :atomics.new(1, [])

    resolver = fn ->
      :atomics.add_get(resolves, 1, 1)
      {:ok, &copy/3}
    end

    opts = Keyword.merge(@opts, address_ttl_ms: 5, request_interval_ms: 20)
    assert :ok = Download.fetch(target, @object, resolver, opts)
    assert :atomics.get(resolves, 1) == 3
    assert File.read!(target) == @data
  end

  test "the rate cap applies to all concurrent workers together", %{target: target} do
    started = System.monotonic_time(:millisecond)
    assert :ok = download(target, &copy/3, concurrency: 3, limit_bps: 4)
    # Allow a one-second initial burst and timer rounding.
    assert System.monotonic_time(:millisecond) - started >= 1_800
    assert File.read!(target) == @data
  end

  test "pausing a stalled request preserves prior ranges", %{target: target} do
    assert_stopped(target, :paused)
    resume(target, [{4, 7}, {8, 11}])
  end

  test "cancelling a stalled request discards the partial download", %{target: target} do
    assert_stopped(target, :cancelled)
    refute File.exists?(target <> ".part")
    refute File.exists?(target <> ".part.meta")
  end

  defp assert_stopped(target, action) do
    owner = self()
    stalled = :atomics.new(1, [])

    fetch = fn
      0, 3, write ->
        write.("abcd")

      4, 7, _ ->
        send(owner, {:stalled, self()})
        :atomics.put(stalled, 1, 1)
        Process.sleep(:infinity)
    end

    progress = fn report ->
      if :atomics.get(stalled, 1) == 1 do
        send(owner, {:progress, report})
        {:error, action}
      else
        :ok
      end
    end

    task = Task.async(fn -> download(target, fetch, progress: progress) end)
    assert_receive {:stalled, worker}, 5_000
    ref = Process.monitor(worker)
    assert {:error, ^action} = Task.await(task, 5_000)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 1_000

    assert_received {:progress,
                     %{
                       bytes: 4,
                       total: 12,
                       completed_parts: 1,
                       total_parts: 3,
                       bytes_per_second: _,
                       eta_seconds: _
                     }}

    refute File.exists?(target)
  end
end
