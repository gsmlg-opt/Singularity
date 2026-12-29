defmodule Singularity.Collectors.RssTest do
  use Singularity.DataCase, async: true
  use Styx.Testing, repo: Singularity.Repo

  alias Singularity.{Collection, HttpClient, Knowledge, Sources}
  alias Singularity.Collectors.Rss
  alias Singularity.Knowledge.{Item, LibraryWorker, WebContent}

  @url "https://news.example.org/channel.xml"
  @now ~U[2026-12-28 01:00:00Z]
  @adapter {HTTP.Test, WebContent}

  setup do
    HTTP.Test.verify_on_exit!()
  end

  defp fixture(name), do: File.read!(Path.expand("../../fixtures/rss/" <> name, __DIR__))

  test "deduplicates RSS URLs, strips description markup and skips broken entries" do
    assert {:ok, [story, external], 1} = Rss.parse(fixture("channel.xml"), @url)
    assert story.title == "Pipeline & queues"
    assert story.summary == "Two queues"
    assert story.url == "https://news.example.org/stories/queues"
    assert story.published_at == ~U[2026-11-25 08:45:12Z]
    assert external.item_attributes["extraction_status"] == "link_only"
    assert {:ok, [], 0} = Rss.parse("<rss><channel/></rss>", @url)
  end

  test "reads Atom alternate links, relative paths and dates" do
    xml = """
    <feed xmlns="http://www.w3.org/2005/Atom">
      <entry>
        <title>流量测试</title>
        <link rel="self" href="self"/>
        <link rel="alternate" href="/testing"/>
        <updated>2026-12-15T13:15:18.901Z</updated>
      </entry>
    </feed>
    """

    assert {:ok, [entry], 0} = Rss.parse(xml, @url)
    assert entry.url == "https://news.example.org/testing"
    assert entry.title == "流量测试"
    assert entry.published_at == ~U[2026-12-15 13:15:18Z]
  end

  test "rejects non-feeds, malformed XML, DTDs and oversized feeds" do
    for input <- [
          "<html/>",
          "<rss>",
          "<!DOCTYPE rss><rss/>",
          "<rss><channel>" <> String.duplicate("<item/>", 251) <> "</channel></rss>"
        ] do
      assert {:error, :invalid_feed} = Rss.parse(input, @url)
    end
  end

  test "keeps network fetches on approved hosts and public addresses" do
    for url <- [
          "file:///tmp/test",
          "http://127.0.0.1/",
          "http://localhost/",
          "https://news.example.org:8443/",
          "https://user@news.example.org/"
        ] do
      assert {:error, :invalid_url} = WebContent.normalize(url)
    end

    for address <- [
          {0, 0, 0, 0},
          {10, 1, 2, 3},
          {172, 31, 0, 1},
          {192, 168, 1, 1},
          {169, 254, 1, 1},
          {100, 86, 0, 1},
          {224, 0, 0, 1}
        ] do
      refute WebContent.public_address?(address)
    end

    assert WebContent.public_address?({93, 184, 216, 34})
    assert {:error, :host_not_allowed} = WebContent.extract("https://books.example.org/")
    assert {:error, _} = Rss.validate_config(%{"url" => "https://books.example.org/"})

    assert {:ok, %{attributes: %{"extraction_status" => "link_only"}} = item} =
             Knowledge.bookmark("https://books.example.org/")

    assert {:error, :host_not_allowed} = Knowledge.refresh_library_item(item.id)
    refute_enqueued(worker: LibraryWorker)
  end

  test "bounded requests reject redirects, oversized and interrupted streams" do
    HTTP.Test.expect(WebContent, fn req ->
      assert req.transport_options[:redirect] == :manual
      HTTP.Test.response(302, "", [{"location", "https://other.example.org"}])
    end)

    assert {:error, {:http_status, 302}} = WebContent.extract(@url)

    HTTP.Test.expect(WebContent, fn _ ->
      HTTP.Test.stream(["start", :binary.copy("x", 4_194_304)])
    end)

    assert {:error, :too_large} = WebContent.get(@url, :feed)

    HTTP.Test.expect(WebContent, fn _ -> HTTP.Test.stream(["partial", {:error, :closed}]) end)
    assert {:error, {:transport, _}} = WebContent.get(@url, :feed)

    HTTP.Test.expect(WebContent, fn req ->
      assert req.method == :post
      assert req.body == "{}"
      assert req.transport_options[:redirect] == :manual
      HTTP.Test.text(:binary.copy("x", 2_097_153))
    end)

    assert {:error, :too_large} = HttpClient.post(@url, [], "{}", @adapter)
  end

  test "feed observations and manual bookmarks share one searchable article" do
    assert {:ok, source} =
             Sources.create_source(%{
               "name" => "Engineering",
               "kind" => "rss",
               "config" => %{"url" => @url}
             })

    assert source.interval_minutes == 60
    assert {:ok, %{queue: "web_content"}} = Collection.enqueue(source.id)

    feed = fixture("channel.xml")

    HTTP.Test.expect(WebContent, fn request ->
      assert request.url.path == "/channel.xml"
      HTTP.Test.stream([feed])
    end)

    assert {:ok, %{item_count: 2, skipped_count: 1, added_count: 2}} =
             Collection.run(source, @now)

    article = Repo.get_by!(Item, url: "https://news.example.org/stories/queues")
    external = Repo.get_by!(Item, url: "https://books.example.org/epub")
    assert_enqueued(worker: LibraryWorker, queue: :web_content, args: %{item_id: article.id})
    refute_enqueued(worker: LibraryWorker, args: %{item_id: external.id})

    html = fixture("article.html")

    HTTP.Test.expect(WebContent, fn request ->
      assert request.url.path == "/stories/queues"
      HTTP.Test.html(html)
    end)

    assert :ok = perform_job(LibraryWorker, %{item_id: article.id})
    story = Knowledge.library_item!(article.id)
    assert story.title == "Single-writer queues"

    assert story.content ==
             "The first pipeline processes entries.\n\nBackpressure prevents overload."

    assert {[result], false} = Knowledge.search_items("Backpressure", 1, 20)
    assert result.id == story.id

    assert {:ok, bookmark} = Knowledge.bookmark(article.url <> "#another")
    assert bookmark.id == story.id
    assert length(Knowledge.list_item_sources(story.id)) == 2

    HTTP.Test.expect(WebContent, fn _ -> HTTP.Test.text(feed) end)

    assert {:ok, %{added_count: 0, removed_count: 0}} =
             Collection.run(source, DateTime.add(@now, 1, :day))

    assert Knowledge.library_item!(story.id).title == story.title
    assert Knowledge.library_item!(story.id).content == story.content
    assert Repo.aggregate(Item, :count) == 2
  end
end
