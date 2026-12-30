defmodule Singularity.Wikipedia.ArchiveTest do
  use ExUnit.Case, async: true
  alias Singularity.Wikipedia.Archive
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    %{path: Path.join(dir, "sample.tar.gz")}
  end

  defp tar(path, files) do
    :ok = :erl_tar.create(String.to_charlist(path), files)
    File.read!(path)
  end

  defp collect(path, bytes) do
    File.write!(path, bytes)
    Archive.stream!(path) |> Enum.to_list()
  end

  test "crosses compression and tar boundaries, preserving CRLF, UTF-8 and EOF rows", %{
    path: path
  } do
    text = :crypto.strong_rand_bytes(200_000) |> Base.encode64()
    row = JSON.encode!(%{"text" => text <> "é"})

    tar =
      tar(path, [
        {~c"first.ndjson", "\n{}\r\n\r\n" <> row},
        {~c"dir/second.ndjson", row <> "\n{}\n"}
      ])

    <<first::binary-size(1000), second::binary>> = tar
    assert collect(path, :zlib.gzip(first) <> :zlib.gzip(second)) == ["{}", row, row, "{}"]
  end

  test "preserves final lines in exact 512-byte members and empty inventories", %{path: path} do
    row = String.duplicate("x", 512)
    raw = tar(path, [{~c"empty.ndjson", ""}, {~c"one.ndjson", row}, {~c"two.ndjson", row}])
    assert collect(path, :zlib.gzip(raw)) == [row, row]
    assert collect(path, :zlib.gzip(<<0::8192>>)) == []
  end

  test "uses PAX paths and rejects non-NDJSON files", %{path: path} do
    name = String.to_charlist(String.duplicate("a", 130) <> ".ndjson")
    assert collect(path, :zlib.gzip(tar(path, [{name, "one"}]))) == ["one"]

    assert_raise ArgumentError, fn ->
      collect(path, :zlib.gzip(tar(path, [{~c"other.txt", "{}"}])))
    end
  end

  test "checks gzip trailer even after a complete tar and checks tar framing independently", %{
    path: path
  } do
    raw = tar(path, [{~c"one.ndjson", "{}\n"}])
    gz = :zlib.gzip(raw)
    crc_pos = byte_size(gz) - 8
    <<first::binary-size(^crc_pos), byte, rest::binary>> = gz

    for bad <- [first, first <> <<Bitwise.bxor(byte, 1)>> <> rest, gz <> "extra"] do
      assert_raise ErlangError, fn -> collect(path, bad) end
    end

    <<_byte, tail::binary>> = raw

    for bad <- [
          <<0, tail::binary>>,
          binary_part(raw, 0, 512),
          binary_part(raw, 0, 1536),
          raw <> "junk"
        ] do
      assert_raise ArgumentError, fn -> collect(path, :zlib.gzip(bad)) end
    end
  end

  # Rewrite a size field, leaving the test payload and the rest of the header intact.
  defp with_size(raw, encoded) do
    <<prefix::binary-size(124), _::binary-size(12), dates::binary-size(12), _::binary-size(8),
      suffix::binary-size(356), tail::binary>> = raw

    left = prefix <> encoded <> dates
    sum = :binary.bin_to_list(left <> "        " <> suffix) |> Enum.sum()
    checksum = Integer.to_string(sum, 8) |> String.pad_leading(6, "0")
    left <> checksum <> <<0, 32>> <> suffix <> tail
  end

  test "understands GNU base-256 sizes used for large archive members", %{path: path} do
    raw = tar(path, [{~c"one.ndjson", "{}\n"}])
    assert collect(path, :zlib.gzip(with_size(raw, <<128, 3::88>>))) == ["{}"]
    # An actual large declared size must not lead to a corresponding allocation.
    assert_raise ArgumentError, fn ->
      collect(path, :zlib.gzip(with_size(raw, <<128, 10_000_000_000::88>>)))
    end
  end

  test "stops at the input bound even without a delimiter and permits early termination", %{
    path: path
  } do
    # Compress a repeated string without constructing a huge tar file on disk.
    chunk = String.duplicate("x", 1024)
    count = 16 * 1024
    size = count * byte_size(chunk) + 4
    raw = tar(path, [{~c"one.ndjson", "{}\nx"}])
    <<prefix::binary-size(516), rest::binary>> = with_size(raw, <<128, size::88>>)
    File.write!(path, :zlib.gzip([prefix, List.duplicate(chunk, count), rest]))
    assert Enum.take(Archive.stream!(path), 1) == ["{}"]

    assert_raise ArgumentError, "Wikipedia row exceeds 16 MiB", fn ->
      Enum.to_list(Archive.stream!(path))
    end
  end
end
