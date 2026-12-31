defmodule Singularity.Wikipedia.ClientTest do
  use ExUnit.Case, async: false
  alias HTTP.Headers
  alias Singularity.Wikipedia.Client

  @path "/v2/snapshots/structured-contents/enwiki_namespace_0"
  @url "https://storage.example.org/archive.tar.gz?signature=test-value"
  @tag_a ~s("tag-1")
  @tag_b ~s("tag-2")
  @manifest %{version: "202612", date_modified: "2026-12-01T05:01:02.001123456Z", record_count: 2}
  @keys ~w(WIKIMEDIA_ENTERPRISE_ACCESS_TOKEN WIKIMEDIA_ENTERPRISE_USERNAME WIKIMEDIA_ENTERPRISE_PASSWORD)
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    HTTP.Test.verify_on_exit!()
    saved = Application.fetch_env(:singularity, Client)
    variables = Map.new(@keys, &{&1, System.get_env(&1)})
    Enum.each(@keys, &System.delete_env/1)

    Application.put_env(:singularity, Client,
      adapter: {HTTP.Test, Client},
      delay_ms: 0,
      max_retries: 0
    )

    on_exit(fn ->
      for {key, value} <- variables do
        if is_nil(value), do: System.delete_env(key), else: System.put_env(key, value)
      end

      case saved do
        :error -> Application.delete_env(:singularity, Client)
        {:ok, value} -> Application.put_env(:singularity, Client, value)
      end
    end)

    %{target: Path.join(dir, "snapshot.tar.gz")}
  end

  defp response(data \\ @manifest) do
    Map.merge(data, %{
      identifier: "enwiki_namespace_0",
      namespace: %{identifier: 0},
      is_part_of: %{identifier: "enwiki"},
      in_language: %{identifier: "en"}
    })
  end

  defp metadata(data \\ @manifest) do
    HTTP.Test.expect(Client, fn req ->
      assert req.method == :get
      assert req.url.host == "api.enterprise.wikimedia.com"
      assert req.url.path == @path
      assert Headers.get(req.headers, "authorization") == "Bearer example"
      HTTP.Test.json(response(data))
    end)
  end

  defp head(etag, manifest \\ @manifest) do
    HTTP.Test.expect(Client, fn req ->
      assert req.method == :head
      assert req.url.path == @path <> "/download"
      assert Headers.get(req.headers, "authorization") == "Bearer example"
      HTTP.Test.response(200, "", [{"etag", etag}, {"content-length", "4"}])
    end)

    metadata(manifest)
  end

  defp redirect(url \\ @url) do
    HTTP.Test.expect(Client, fn req ->
      assert req.method == :get
      assert req.url.path == @path <> "/download"
      assert req.transport_options[:redirect] == :manual
      assert Headers.get(req.headers, "authorization") == "Bearer example"
      refute Headers.get(req.headers, "range")
      HTTP.Test.response(307, "ignored", [{"location", url}])
    end)
  end

  defp interrupted(file) do
    head(@tag_a)
    redirect()

    HTTP.Test.expect(Client, fn req ->
      assert req.url.host == "storage.example.org"
      refute Headers.get(req.headers, "authorization")
      refute Headers.get(req.headers, "range")

      HTTP.Test.stream(["ab", {:error, :closed}],
        headers: [{"etag", @tag_a}, {"content-length", "4"}]
      )
    end)

    assert {:error, :download_incomplete} = Client.download(@manifest, file, "example")
    refute File.exists?(file)
    assert File.read!(file <> ".part") == "ab"
    metadata = File.read!(file <> ".part.meta")
    assert byte_size(metadata) > 0
    refute metadata =~ "example"
    refute metadata =~ "signature"
    refute metadata =~ "test-value"
  end

  test "credentials remain on the API host and static tokens bypass login" do
    refute Client.configured?()
    assert {:error, :wikipedia_not_configured} = Client.info()
    System.put_env("WIKIMEDIA_ENTERPRISE_USERNAME", "TEST")
    System.put_env("WIKIMEDIA_ENTERPRISE_PASSWORD", "fixture")
    assert Client.configured?()

    HTTP.Test.expect(Client, fn req ->
      assert req.method == :post
      assert req.url.host == "auth.enterprise.wikimedia.com"
      assert req.url.path == "/v1/login"
      assert JSON.decode!(req.body) == %{"username" => "test", "password" => "fixture"}
      HTTP.Test.json(%{access_token: "example", refresh_token: "never-saved"})
    end)

    metadata()
    assert {:ok, @manifest} = Client.info()
    System.put_env("WIKIMEDIA_ENTERPRISE_ACCESS_TOKEN", "override")
    assert {:ok, "override"} = Client.session()
    System.put_env("WIKIMEDIA_ENTERPRISE_ACCESS_TOKEN", "unsafe\r\nvalue")
    assert {:error, :wikipedia_unauthorized} = Client.session()
  end

  test "rejects malformed and unrelated manifests and strips response errors" do
    for data <- [
          "",
          "[]",
          "{}",
          "bad",
          JSON.encode!(response(%{@manifest | record_count: 0})),
          JSON.encode!(%{response() | identifier: "enwiki_namespace_6"}),
          JSON.encode!(%{response() | in_language: %{identifier: "unexpected"}}),
          JSON.encode!(%{response() | namespace: %{identifier: 6}})
        ] do
      assert {:error, :invalid_snapshot_info} = Client.parse_info(data)
    end

    HTTP.Test.expect(Client, fn _ -> HTTP.Test.response(401, "sensitive") end)
    assert {:error, :wikipedia_unauthorized} = Client.info("example")
    HTTP.Test.expect(Client, fn _ -> HTTP.Test.status(429) end)
    assert {:error, :wikipedia_rate_limited} = Client.info("example")
  end

  test "resume verifies exact bytes and never forwards the token or fetches a second redirect", %{
    target: file
  } do
    interrupted(file)
    head(@tag_a)
    redirect(@url <> "2")

    HTTP.Test.expect(Client, fn req ->
      assert req.transport_options[:redirect] == :manual
      assert Headers.get(req.headers, "authorization") == nil
      assert Headers.get(req.headers, "range") == "bytes=2-"
      assert Headers.get(req.headers, "if-range") == @tag_a
      assert req.url.query == "signature=test-value2"

      HTTP.Test.stream(["c", "d"],
        status: 206,
        headers: [{"etag", @tag_a}, {"content-range", "bytes 2-3/4"}, {"content-length", "2"}]
      )
    end)

    assert :ok = Client.download(@manifest, file, "example")
    assert File.read!(file) == "abcd"
    refute File.exists?(file <> ".part")
    refute File.exists?(file <> ".part.meta")
  end

  defp segment(body, range, tag) do
    HTTP.Test.stream([body],
      status: 206,
      headers: [
        {"etag", tag},
        {"content-range", "bytes #{range}/4"},
        {"content-length", to_string(byte_size(body))}
      ]
    )
  end

  test "parallel ranges share one signed redirect and never carry credentials", %{target: file} do
    head(@tag_a)
    redirect()

    HTTP.Test.expect(Client, 2, fn req ->
      assert req.url.host == "storage.example.org"
      assert req.url.query == "signature=test-value"
      assert req.transport_options[:redirect] == :manual
      refute Headers.get(req.headers, "authorization")
      assert Headers.get(req.headers, "if-range") == @tag_a

      case Headers.get(req.headers, "range") do
        "bytes=0-2" -> segment("abc", "0-2", @tag_a)
        "bytes=3-" -> segment("d", "3-3", @tag_a)
      end
    end)

    assert :ok = Client.download(@manifest, file, "example", chunk_size: 3, concurrency: 2)
    assert File.read!(file) == "abcd"
    refute File.exists?(file <> ".part.meta")
  end

  test "long requests group multiple parts and renew an expired address", %{target: file} do
    head(@tag_a)
    redirect()
    HTTP.Test.expect(Client, fn _ -> HTTP.Test.response(403, "expired") end)
    redirect(@url <> "2")

    HTTP.Test.expect(Client, fn req ->
      assert req.url.query == "signature=test-value2"
      refute Headers.get(req.headers, "authorization")
      HTTP.Test.stream(["abc", "d"], headers: [{"etag", @tag_a}])
    end)

    assert :ok =
             Client.download(@manifest, file, "example",
               chunk_size: 1,
               concurrency: 1,
               max_retries: 1
             )

    assert File.read!(file) == "abcd"
  end

  test "a fresh signed URL resumes only unfinished ranges after an expired transfer", %{
    target: file
  } do
    head(@tag_a)
    redirect()

    HTTP.Test.expect(Client, fn req ->
      assert Headers.get(req.headers, "range") == "bytes=0-1"
      segment("ab", "0-1", @tag_a)
    end)

    HTTP.Test.expect(Client, fn req ->
      assert Headers.get(req.headers, "range") == "bytes=2-"
      HTTP.Test.response(403, "expired")
    end)

    opts = [chunk_size: 2, concurrency: 1, group_ranges: false]
    assert {:error, :download_failed} = Client.download(@manifest, file, "example", opts)
    refute File.exists?(file)
    head(@tag_a)
    redirect(@url <> "2")

    HTTP.Test.expect(Client, fn req ->
      assert req.url.query == "signature=test-value2"
      assert Headers.get(req.headers, "range") == "bytes=2-"
      segment("cd", "2-3", @tag_a)
    end)

    assert :ok = Client.download(@manifest, file, "example", opts)
    assert File.read!(file) == "abcd"
  end

  test "rotation during a segmented transfer rejects the changed bytes before writing", %{
    target: file
  } do
    head(@tag_a)
    redirect()

    HTTP.Test.expect(Client, fn req ->
      assert Headers.get(req.headers, "range") == "bytes=0-1"
      segment("ab", "0-1", @tag_a)
    end)

    HTTP.Test.expect(Client, fn req ->
      assert Headers.get(req.headers, "range") == "bytes=2-"
      segment("ZZ", "2-3", @tag_b)
    end)

    opts = [chunk_size: 2, concurrency: 1, group_ranges: false]
    assert {:error, :snapshot_rotated} = Client.download(@manifest, file, "example", opts)
    refute File.exists?(file)
    refute File.read!(file <> ".part") =~ "ZZ"

    head(@tag_b)
    redirect(@url <> "2")

    HTTP.Test.expect(Client, fn req ->
      assert req.url.query == "signature=test-value2"
      assert Headers.get(req.headers, "range") == "bytes=0-1"
      assert Headers.get(req.headers, "if-range") == @tag_b
      segment("12", "0-1", @tag_b)
    end)

    HTTP.Test.expect(Client, fn req ->
      assert Headers.get(req.headers, "range") == "bytes=2-"
      segment("34", "2-3", @tag_b)
    end)

    assert :ok = Client.download(@manifest, file, "example", opts)
    assert File.read!(file) == "1234"
  end

  test "a bounded first range rejects a full response or mismatched end offset", %{target: file} do
    for response <- [
          fn -> HTTP.Test.response(200, "ab", [{"etag", @tag_a}]) end,
          fn -> segment("ab", "0-2", @tag_a) end
        ] do
      head(@tag_a)
      redirect()

      HTTP.Test.expect(Client, fn req ->
        assert Headers.get(req.headers, "range") == "bytes=0-1"
        response.()
      end)

      assert {:error, :invalid_range} =
               Client.download(@manifest, file, "example",
                 chunk_size: 2,
                 concurrency: 1,
                 group_ranges: false
               )

      refute File.exists?(file)
      refute File.read!(file <> ".part") =~ "ab"
    end
  end

  test "bad ranges, ignored Range and object rotation cannot corrupt a partial bundle", %{
    target: file
  } do
    interrupted(file)

    for {status, response, reason} <- [
          {206, [{"etag", @tag_a}, {"content-range", "bytes 1-2/4"}], :invalid_range},
          {206, [{"etag", @tag_b}, {"content-range", "bytes 2-3/4"}], :snapshot_rotated},
          {307, [{"location", @url}], :download_failed},
          {200, [{"etag", @tag_a}], :invalid_range}
        ] do
      head(@tag_a)
      redirect()
      HTTP.Test.expect(Client, fn _ -> HTTP.Test.response(status, "ZZ", response) end)
      assert {:error, ^reason} = Client.download(@manifest, file, "example")
      assert File.read!(file <> ".part") == "ab"
      refute File.exists?(file)
    end

    head(@tag_b)
    redirect()

    HTTP.Test.expect(Client, fn req ->
      refute Headers.get(req.headers, "range")
      HTTP.Test.stream(["123", "4"], headers: [{"etag", @tag_b}])
    end)

    assert :ok = Client.download(@manifest, file, "example")
    assert File.read!(file) == "1234"
  end

  test "rotating the manifest between Info and HEAD prevents a wrong-version publication", %{
    target: file
  } do
    head(@tag_b, %{@manifest | version: "next"})
    assert {:error, :snapshot_rotated} = Client.download(@manifest, file, "example")
    refute File.exists?(file)
  end

  test "rejects unsafe, unsigned and ambiguous redirects", %{target: file} do
    for url <- [
          "http://files.example.org/x?sig=1",
          "https://localhost/x?sig=1",
          "https://127.0.0.1/x?sig=1",
          "https://name:pass@files.example.org/x?sig=1",
          "https://files.example.org:80/x?sig=1",
          "https://files.example.org/x",
          @url <> "#fragment"
        ] do
      head(@tag_a)
      redirect(url)
      assert {:error, :unsafe_download_url} = Client.download(@manifest, file, "example")
    end

    refute File.exists?(file)
  end

  test "a full-size partial followed by an overrun must restart", %{target: file} do
    head(@tag_a)
    redirect()

    HTTP.Test.expect(Client, fn _ ->
      HTTP.Test.stream(["abcd", "extra"], headers: [{"etag", @tag_a}])
    end)

    assert {:error, :too_large} = Client.download(@manifest, file, "example")
    refute File.exists?(file)
    head(@tag_a)
    redirect()

    HTTP.Test.expect(Client, fn req ->
      refute Headers.get(req.headers, "range")
      HTTP.Test.response(200, "1234", [{"etag", @tag_a}])
    end)

    assert :ok = Client.download(@manifest, file, "example")
    assert File.read!(file) == "1234"
  end

  test "HEAD requires a strong identity and a bounded positive object length", %{target: file} do
    for headers <- [
          [],
          [{"content-length", "4"}],
          [{"content-length", "4"}, {"etag", ~s(W/"weak")}],
          [{"content-length", "0"}, {"etag", @tag_a}],
          [{"content-length", "999999999999"}, {"etag", @tag_a}]
        ] do
      HTTP.Test.expect(Client, fn _ -> HTTP.Test.response(200, "", headers) end)
      assert {:error, :invalid_snapshot_headers} = Client.download(@manifest, file, "example")
    end

    refute File.exists?(file <> ".part")
  end

  test "never publishes a short response or follows a staging symlink", %{target: file} do
    head(@tag_a)
    redirect()
    HTTP.Test.expect(Client, fn _ -> HTTP.Test.response(200, "x", [{"etag", @tag_a}]) end)
    assert {:error, :download_incomplete} = Client.download(@manifest, file, "example")
    File.rename!(file <> ".part", file <> ".original")
    File.ln_s!(file <> ".original", file <> ".part")
    head(@tag_a)
    assert {:error, :invalid_snapshot_file} = Client.download(@manifest, file, "example")
    refute File.exists?(file)
    assert File.read!(file <> ".original") == "x"
  end
end
