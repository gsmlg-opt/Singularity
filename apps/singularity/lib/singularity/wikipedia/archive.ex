defmodule Singularity.Wikipedia.Archive do
  @moduledoc """
  Stream NDJSON out of a Wikimedia tar.gz without extracting paths or buffering files.

  The consumer must exhaust the enumerable before publishing a snapshot. The gzip
  checksum and the tar end markers are verified only when the stream finishes.
  """

  @block 512
  @zero <<0::4096>>
  @max_line 16 * 1024 * 1024
  @max_pax 64 * 1024

  @spec stream!(Path.t()) :: Enumerable.t()
  def stream!(path) do
    path
    |> File.stream!(64 * 1024, [:raw])
    |> Stream.transform(&open/0, &inflate/2, &finish/1, &:zlib.close/1)
    |> Stream.transform(fn -> {:header, "", %{}} end, &tar/2, &check_end/1, fn _ -> :ok end)
    |> Stream.transform({[], 0}, &lines/2)
  end

  defp open do
    z = :zlib.open()
    # As in :zlib.gunzip/1, process all members, including any trailing bytes.
    :ok = :zlib.inflateInit(z, 31, :reset)
    z
  end

  defp inflate(bytes, z) do
    chunks =
      Stream.unfold(bytes, fn
        :done ->
          nil

        data ->
          case :zlib.safeInflate(z, data) do
            {:continue, out} -> {IO.iodata_to_binary(out), []}
            {:finished, out} -> {IO.iodata_to_binary(out), :done}
          end
      end)

    {chunks, z}
  end

  defp finish(z) do
    :ok = :zlib.inflateEnd(z)
    {[], z}
  end

  # The tar decoder yields only chunks of actual file contents. Separate member
  # boundaries prevent a file with no final newline from swallowing the next row.
  defp tar(bytes, state) do
    {events, state} = consume(bytes, state, [])
    {Enum.reverse(events), state}
  end

  defp consume("", state, acc), do: {acc, state}

  defp consume(bytes, {:header, pending, pax}, acc) do
    needed = @block - byte_size(pending)

    case bytes do
      <<tail::binary-size(^needed), rest::binary>> ->
        consume(rest, header(pending <> tail, pax), acc)

      _ ->
        {acc, {:header, pending <> bytes, pax}}
    end
  end

  defp consume(bytes, {:data, remaining, pad}, acc) do
    if byte_size(bytes) < remaining do
      {[bytes | acc], {:data, remaining - byte_size(bytes), pad}}
    else
      <<chunk::binary-size(^remaining), rest::binary>> = bytes
      consume(rest, padding(pad, %{}), [:member_end, chunk | acc])
    end
  end

  defp consume(bytes, {:pax, remaining, pad, pending}, acc) do
    if byte_size(bytes) < remaining do
      {acc, {:pax, remaining - byte_size(bytes), pad, pending <> bytes}}
    else
      <<chunk::binary-size(^remaining), rest::binary>> = bytes
      consume(rest, padding(pad, pax(pending <> chunk, %{})), acc)
    end
  end

  defp consume(bytes, {:padding, remaining, pax}, acc) do
    take = min(remaining, byte_size(bytes))
    <<pad::binary-size(^take), rest::binary>> = bytes
    zeros!(pad)
    consume(rest, padding(remaining - take, pax), acc)
  end

  defp consume(bytes, {:end, count}, acc) do
    zeros!(bytes)
    {acc, {:end, count + byte_size(bytes)}}
  end

  defp zeros!(data) do
    if data != :binary.copy(<<0>>, byte_size(data)), do: invalid!()
  end

  defp padding(0, pax), do: {:header, "", pax}
  defp padding(count, pax), do: {:padding, count, pax}

  defp check_end({:end, count} = state) when count >= 2 * @block and rem(count, @block) == 0,
    do: {[], state}

  defp check_end(_), do: invalid!()

  defp header(@zero, pax) when map_size(pax) == 0, do: {:end, @block}

  defp header(block, pax) do
    <<left::binary-size(148), checksum::binary-size(8), right::binary>> = block
    sum = :binary.bin_to_list(left <> "        " <> right) |> Enum.sum()
    if sum != octal(checksum), do: invalid!()

    <<name::binary-size(100), _::binary-size(24), raw_size::binary-size(12), _::binary-size(20),
      kind, _::binary>> = block

    # Archives larger than the classic 8 GiB field use PAX size or GNU base-256.
    size =
      case raw_size do
        <<128, n::88>> -> n
        _ -> octal(raw_size)
      end

    size = Map.get(pax, "size", size)
    pad = rem(@block - rem(size, @block), @block)

    case kind do
      ?5 when size == 0 ->
        {:header, "", %{}}

      ?x when size in 1..@max_pax and map_size(pax) == 0 ->
        {:pax, size, pad, ""}

      type when type in [?0, 0] ->
        path = Map.get(pax, "path", hd(:binary.split(name, <<0>>)))
        if not String.ends_with?(path, ".ndjson"), do: invalid!()
        if size == 0, do: {:header, "", %{}}, else: {:data, size, pad}

      _ ->
        invalid!()
    end
  end

  defp octal(field) do
    value = field |> :binary.split(<<0>>) |> hd() |> String.trim()

    case Integer.parse(value, 8) do
      {n, ""} when n >= 0 -> n
      _ -> invalid!()
    end
  end

  # A POSIX extended header is a sequence of "<length> <key>=<value>\n".
  defp pax("", fields), do: fields

  defp pax(data, fields) do
    with {length, " " <> tail} <- Integer.parse(data),
         size when size > 0 <- length - (byte_size(data) - byte_size(tail)) - 1,
         <<record::binary-size(^size), ?\n, rest::binary>> <- tail,
         [key, value] <- :binary.split(record, "=") do
      fields =
        case key do
          "size" ->
            case Integer.parse(value) do
              {n, ""} when n >= 0 -> Map.put(fields, key, n)
              _ -> invalid!()
            end

          "path" ->
            Map.put(fields, key, value)

          _ ->
            fields
        end

      pax(rest, fields)
    else
      _ -> invalid!()
    end
  end

  defp lines(:member_end, line), do: {complete(line, []), {[], 0}}
  defp lines(bytes, line), do: split(bytes, line, [])

  defp split(bytes, pending, acc) do
    case :binary.split(bytes, "\n") do
      [tail] -> {Enum.reverse(acc), append(tail, pending)}
      [line, rest] -> split(rest, {[], 0}, complete(append(line, pending), acc))
    end
  end

  defp append("", pending), do: pending

  defp append(bytes, {chunks, size}) do
    size = size + byte_size(bytes)
    if size > @max_line, do: raise(ArgumentError, "Wikipedia row exceeds 16 MiB")
    {[bytes | chunks], size}
  end

  defp complete({[], 0}, acc), do: acc

  defp complete({chunks, _}, acc) do
    # A batch may outlive the inflater chunk. Copy sub-binaries, but avoid a
    # second allocation when the row already spans multiple chunks.
    row =
      case chunks do
        [bytes] -> :binary.copy(bytes)
        _ -> chunks |> Enum.reverse() |> IO.iodata_to_binary()
      end

    case String.trim_trailing(row, "\r") do
      "" -> acc
      row -> [row | acc]
    end
  end

  defp invalid!, do: raise(ArgumentError, "invalid or incomplete Wikipedia tar archive")
end
