defmodule Singularity.CollectorHTTPTest do
  use Singularity.DataCase, async: true
  alias Singularity.Collector.HTTP, as: CollectorHTTP
  alias Singularity.Collector.Page
  alias Singularity.Collectors.{GithubStars, GithubTrending, Rss}
  alias Singularity.GitHub
  alias Singularity.Knowledge.WebContent

  @url "https://news.example.org/feed"
  @now ~U[2026-12-29 12:00:00Z]
  @modified "Mon, 28 Dec 2026 22:00:00 GMT"
  @etag ~s(W/"1")
  @validators %{"etag" => @etag, "last_modified" => @modified}
  @opts [adapter: {HTTP.Test, __MODULE__}, now: @now]

  setup do
    HTTP.Test.verify_on_exit!()
  end

  test "RSS returns exact bytes for replay and validates subsequent requests" do
    headers = [{"etag", @etag}, {"last-modified", @modified}, {"set-cookie", "private"}]
    feed = "<rss><channel/></rss>"

    HTTP.Test.expect(WebContent, fn req ->
      assert req.transport_options[:redirect] == :manual
      assert HTTP.Headers.get(req.headers, "if-none-match") == nil
      HTTP.Test.response(200, feed, headers)
    end)

    config = %{"url" => @url}

    assert {:ok, %Page{body: ^feed, validators: @validators}} =
             Rss.fetch_page(config, @now, %{}, %{})

    assert {:ok, %{entries: []}, nil} = Rss.parse_page(config, @now, %{}, feed)

    HTTP.Test.expect(WebContent, fn req ->
      assert HTTP.Headers.get(req.headers, "if-none-match") == @etag
      assert HTTP.Headers.get(req.headers, "if-modified-since") == @modified
      assert HTTP.Headers.get(req.headers, "cookie") == nil
      HTTP.Test.status(304)
    end)

    assert :not_modified = Rss.fetch_page(config, @now, %{}, @validators)

    assert {:error, :host_not_allowed} =
             Rss.fetch_page(%{"url" => "https://other.example.org"}, @now, %{}, @validators)
  end

  test "unsolicited 304, malformed validators and authenticated cache reuse fail closed" do
    HTTP.Test.expect(__MODULE__, fn req ->
      assert HTTP.Headers.get(req.headers, "if-none-match") == nil
      assert HTTP.Headers.get(req.headers, "if-modified-since") == nil
      HTTP.Test.status(304)
    end)

    invalid = %{"etag" => "a\r\nbad", "last_modified" => String.duplicate("x", 1025)}
    assert {:error, {:http_status, 304}} = CollectorHTTP.get(@url, invalid, @opts)

    HTTP.Test.expect(__MODULE__, fn req ->
      assert HTTP.Headers.get(req.headers, "if-none-match") == nil
      assert HTTP.Headers.get(req.headers, "authorization") == "Bearer abc"
      HTTP.Test.response(200, "new", [{"etag", @etag}])
    end)

    assert {:ok, %Page{body: "new", validators: fields}} =
             CollectorHTTP.get(
               @url,
               @validators,
               @opts ++ [headers: [{"Authorization", "Bearer abc"}]]
             )

    assert fields == %{}
  end

  test "backoff understands Retry-After seconds, HTTP dates, quota reset and unreasonable delays" do
    reset = Integer.to_string(DateTime.to_unix(@now) + 94)

    for {status, headers, delay} <- [
          {503, [{"retry-after", "Tue, 29 Dec 2026 12:01:26 GMT"}], 86},
          {429, [{"retry-after", "95"}], 95},
          {429, [{"retry-after", "9000000"}], 86_400},
          {403, [{"x-ratelimit-remaining", "0"}, {"x-ratelimit-reset", reset}], 94}
        ] do
      HTTP.Test.expect(__MODULE__, fn _ -> HTTP.Test.response(status, "", headers) end)
      assert {:error, {:rate_limited, ^delay}} = CollectorHTTP.get(@url, %{}, @opts)
    end

    HTTP.Test.expect(__MODULE__, fn _ ->
      HTTP.Test.response(403, "", [{"retry-after", "invalid"}])
    end)

    assert {:error, {:http_status, 403}} = CollectorHTTP.get(@url, %{}, @opts)
  end

  test "bounded pages never parse partial responses and redirects are refused" do
    assert {:error, :invalid_limit} = CollectorHTTP.get(@url, %{}, @opts ++ [limit: 16_777_217])
    HTTP.Test.expect(__MODULE__, fn _ -> HTTP.Test.stream(["a", "bbb"]) end)
    assert {:error, :too_large} = CollectorHTTP.get(@url, %{}, @opts ++ [limit: 3])

    HTTP.Test.expect(__MODULE__, fn _ ->
      HTTP.Test.response(302, "", [{"location", "https://other.example.org"}])
    end)

    assert {:error, {:http_status, 302}} = CollectorHTTP.get(@url, %{}, @opts)
  end

  @tag :tmp_dir
  test "streams assets by digest, never clobbers files and cleans staging files", %{tmp_dir: dir} do
    target = Path.join(dir, "object")
    hash = :crypto.hash(:sha256, "abcd") |> Base.encode16(case: :lower)
    opts = @opts ++ [limit: 4, sha256: hash]
    HTTP.Test.expect(__MODULE__, fn _ -> HTTP.Test.stream(["ab", "cd"]) end)
    assert {:ok, %{sha256: ^hash, size: 4}} = CollectorHTTP.download(@url, target, opts)
    assert File.read!(target) == "abcd"
    HTTP.Test.expect(__MODULE__, fn _ -> HTTP.Test.text("xyz") end)
    assert {:error, :eexist} = CollectorHTTP.download(@url, target, @opts ++ [limit: 4])
    assert File.read!(target) == "abcd"
    assert File.ls!(dir) == ["object"]
  end

  @tag :tmp_dir
  test "stream errors, bad hashes, oversized downloads and error bodies leave no files", %{
    tmp_dir: dir
  } do
    target = Path.join(dir, "asset")
    opts = @opts ++ [limit: 4, sha256: String.duplicate("0", 64)]
    HTTP.Test.expect(__MODULE__, fn _ -> HTTP.Test.stream(["ab", {:error, :closed}]) end)
    assert {:error, {:transport, _}} = CollectorHTTP.download(@url, target, opts)
    HTTP.Test.expect(__MODULE__, fn _ -> HTTP.Test.stream(["ab", "cde"]) end)
    assert {:error, :too_large} = CollectorHTTP.download(@url, target, opts)
    HTTP.Test.expect(__MODULE__, fn _ -> HTTP.Test.text("bad") end)
    assert {:error, :checksum_mismatch} = CollectorHTTP.download(@url, target, opts)
    HTTP.Test.expect(__MODULE__, fn _ -> HTTP.Test.status(404) end)
    assert {:error, {:http_status, 404}} = CollectorHTTP.download(@url, target, opts)
    assert File.ls!(dir) == []
  end

  test "Trending parses captured bytes without another request" do
    config = %{"since" => "weekly"}
    fixture = File.read!(Path.expand("../fixtures/github_trending/minimal.html", __DIR__))

    HTTP.Test.expect(GithubTrending, fn req ->
      assert HTTP.Headers.get(req.headers, "if-none-match") == @etag
      HTTP.Test.html(fixture)
    end)

    assert {:ok, %Page{body: raw}} = GithubTrending.fetch_page(config, @now, %{}, @validators)

    assert {:ok, %{entries: [_, _], skipped: 1}, nil} =
             GithubTrending.parse_page(config, @now, %{}, raw)
  end

  test "Stars validates every mutable page, including the final empty page" do
    user = %{"user" => "gsmlg"}

    HTTP.Test.expect(GitHub, fn req ->
      assert HTTP.Headers.get(req.headers, "if-none-match") == nil
      assert req.url.path == "/users/gsmlg/starred"
      assert URI.decode_query(req.url.query)["page"] == "2"
      HTTP.Test.json([])
    end)

    first = JSON.encode!(List.duplicate(nil, 100))

    assert {:ok, %{entries: [], skipped: 100}, %{"page" => 2} = next} =
             GithubStars.parse_page(user, @now, %{}, first)

    assert {:ok, %Page{body: raw}} = GithubStars.fetch_page(user, @now, next, @validators)

    assert {:ok, %{complete: true, entries: []}, nil} =
             GithubStars.parse_page(user, @now, next, raw)

    assert {:error, :too_many_stars} =
             GithubStars.parse_page(user, @now, %{"page" => 101}, "[{}]")

    assert {:error, :invalid_response} = GithubStars.parse_page(user, @now, %{}, "{}")
  end
end
