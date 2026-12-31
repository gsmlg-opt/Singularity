defmodule Singularity.Download.Checkpoint do
  @moduledoc false
  # A sparse file's length says nothing about which ranges are safe to reuse.
  # Each entry represents a verified prefix of a fixed, non-overlapping part.
  @max_meta 8 * 1024 * 1024
  @read_size 1024 * 1024

  def open(target, %{version: version, size: size, etag: etag}, chunk_size, progress, fun) do
    part = target <> ".part"
    meta = part <> ".meta"
    identity = :crypto.hash(:sha256, JSON.encode!([version, size, etag]))

    with {:ok, length} <- file_size(part),
         {:ok, meta_size} <- file_size(meta),
         {:ok, _} <- file_size(meta <> ".tmp"),
         :ok <- absent(target),
         {:ok, file} <- File.open(part, [:raw, :binary, :read, :write]) do
      try do
        storage = %{
          file: file,
          part: part,
          meta: meta,
          identity: Base.encode16(identity),
          size: size,
          chunk_size: chunk_size,
          progress: progress
        }

        with :ok <- File.chmod(part, 0o600),
             {:ok, parts} <- restore(storage, identity, length, meta_size),
             :ok <- save(storage, parts) do
          fun.(storage, parts)
        end
      catch
        {:halt_recovery, reason} -> {:error, reason}
      after
        :file.close(file)
      end
    end
  end

  defp absent(target) do
    case file_size(target) do
      {:ok, nil} -> :ok
      _ -> {:error, :invalid_snapshot_file}
    end
  end

  defp file_size(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, links: 1, size: size}} -> {:ok, size}
      {:error, :enoent} -> {:ok, nil}
      _ -> {:error, :invalid_snapshot_file}
    end
  end

  defp restore(storage, marker, length, meta_size) do
    %{identity: id, chunk_size: chunk, size: size} = storage
    data = if is_integer(meta_size) and meta_size <= @max_meta, do: File.read(storage.meta)

    decoded =
      case data do
        {:ok, ^marker} when is_integer(length) and length < size -> :legacy
        {:ok, raw} -> JSON.decode(raw)
        _ -> :invalid
      end

    case decoded do
      :legacy ->
        # v0.11.0 appended sequentially and stored only the identity hash.
        {:ok, recover(storage, fn _, start, len -> {min(len, length - start), :legacy} end)}

      {:ok, %{"id" => ^id, "chunk" => ^chunk, "ranges" => ranges}}
      when is_map(ranges) and is_integer(length) and length <= size ->
        {:ok,
         recover(storage, fn index, _, _ ->
           case ranges[Integer.to_string(index)] do
             [n, digest] when is_binary(digest) -> {n, digest}
             _ -> {0, nil}
           end
         end)}

      _ ->
        with :ok <- remove(storage.meta), :ok <- :file.truncate(storage.file), do: {:ok, %{}}
    end
  end

  defp recover(storage, lookup) do
    %{file: file, size: size, chunk_size: chunk} = storage
    total = div(size - 1, chunk) + 1

    initial = %{
      bytes: 0,
      completed_parts: 0,
      total: size,
      total_parts: total,
      bytes_per_second: 0,
      eta_seconds: nil
    }

    # Rescanning a multi-GB file can itself take minutes. Keep the source
    # responsive, counting only prefixes whose hashes we have verified.
    {parts, _, _} =
      Enum.reduce(0..(total - 1), {%{}, initial, now()}, fn index, {ranges, stats, due} ->
        start = index * chunk
        len = min(chunk, size - start)

        case lookup.(index, start, len) do
          {n, expected} when is_integer(n) and n > 0 and n <= len ->
            tick = fn -> storage.progress.(stats) end
            {ctx, next} = hash(file, start, n, :crypto.hash_init(:sha256), due, tick)

            if ctx && (expected == :legacy or digest(ctx) == expected) do
              added = if n == len, do: 1, else: 0

              stats = %{
                stats
                | bytes: stats.bytes + n,
                  completed_parts: stats.completed_parts + added
              }

              {Map.put(ranges, index, entry(n, ctx, n == len)), stats, next}
            else
              {ranges, stats, next}
            end

          _ ->
            {ranges, stats, due}
        end
      end)

    parts
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp hash(_, _, 0, ctx, due, _), do: {ctx, due}

  defp hash(file, offset, remaining, ctx, due, tick) do
    due =
      if now() >= due do
        case tick.() do
          :ok -> now() + 1000
          {:error, reason} -> throw({:halt_recovery, reason})
        end
      else
        due
      end

    n = min(@read_size, remaining)

    case :file.pread(file, offset, n) do
      {:ok, data} when byte_size(data) == n ->
        hash(file, offset + n, remaining - n, :crypto.hash_update(ctx, data), due, tick)

      _ ->
        {nil, due}
    end
  end

  defp digest(ctx), do: Base.encode16(:crypto.hash_final(ctx))
  defp entry(n, ctx, true), do: %{bytes: n, digest: digest(ctx), done: true}
  defp entry(n, ctx, false), do: %{bytes: n, ctx: ctx, done: false}

  def empty, do: entry(0, :crypto.hash_init(:sha256), false)
  def complete(prefix), do: entry(prefix.bytes, prefix.ctx, true)

  def append(prefix, bytes) do
    entry(prefix.bytes + byte_size(bytes), :crypto.hash_update(prefix.ctx, bytes), false)
  end

  def save(storage, parts) do
    %{file: file, meta: meta, identity: id, size: size, chunk_size: chunk} = storage
    # A full byte count before a clean end-of-stream is not a complete part.
    ranges =
      for {index, p} <- parts,
          p.bytes > 0,
          p.done or p.bytes < min(chunk, size - index * chunk),
          into: %{} do
        {Integer.to_string(index), [p.bytes, if(p.done, do: p.digest, else: digest(p.ctx))]}
      end

    tmp = meta <> ".tmp"

    with :ok <- :file.sync(file),
         :ok <- remove(tmp),
         :ok <-
           File.write(tmp, JSON.encode!(%{id: id, chunk: chunk, ranges: ranges}), [
             :exclusive,
             :sync
           ]),
         :ok <- File.rename(tmp, meta),
         do: :ok
  end

  def publish(%{file: file, part: part, meta: meta, size: size}, target) do
    with :ok <- :file.sync(file),
         {:ok, ^size} <- :file.position(file, :eof),
         :ok <- absent(target),
         :ok <- File.rename(part, target) do
      remove(meta)
      :ok
    else
      {:ok, _} -> {:error, :download_incomplete}
      error -> error
    end
  end

  def discard(target) do
    part = target <> ".part"
    with :ok <- remove(part <> ".meta.tmp"), :ok <- remove(part <> ".meta"), do: remove(part)
  end

  defp remove(path) do
    case File.rm(path) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end
end
