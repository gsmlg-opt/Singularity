defmodule Singularity.PassageSearchTest do
  use Singularity.DataCase, async: false
  import Singularity.Fixtures
  alias Singularity.Knowledge
  alias Singularity.Knowledge.{Chunks, ChunkWorker, Dictionary, Embeddings, Reranker, Search}

  setup do
    HTTP.Test.verify_on_exit!()

    for key <- [Dictionary, Embeddings, Reranker] do
      old = Application.fetch_env(:singularity, key)
      Application.delete_env(:singularity, key)

      on_exit(fn ->
        case old do
          {:ok, opts} -> Application.put_env(:singularity, key, opts)
          :error -> Application.delete_env(:singularity, key)
        end
      end)
    end

    :ok
  end

  test "overlap covers a term crossing a Unicode window and every field replays" do
    text = String.duplicate("👩🏽‍💻", 895) <> " boundarytoken " <> String.duplicate("文", 1700)

    item =
      project_fixture(content: text, readme: "README", instruction: "manual", summary: "summary")

    assert :ok = ChunkWorker.perform(%{})
    assert :done = Chunks.refresh(1)
    passages = Enum.to_list(Chunks.passages(item))
    assert length(passages) == 7
    assert Enum.map(passages, & &1.ordinal) == Enum.to_list(0..6)
    assert Repo.aggregate("knowledge_chunks", :count) == 7

    for row <- passages do
      assert row.size in 1..900
      source = Map.fetch!(item, String.to_existing_atom(row.section))
      assert String.slice(source, row.start_offset, row.size) == row.body
    end

    assert {:ok, %{results: [%{passage: p}]}} = Knowledge.agent_search(%{"q" => "boundarytoken"})
    assert p.text =~ "boundarytoken"
    assert p.citation.offset == 820
    updated = Repo.update!(change(item, content: "new revision"))
    assert Repo.aggregate("knowledge_chunks", :count) == 0
    assert updated.revision == 2
    assert {:ok, replay} = Knowledge.agent_read(JSON.decode!(JSON.encode!(p.citation)))
    assert replay.text == p.text
    assert replay.revision == 1
  end

  test "a blank line across the overlap step still counts one paragraph" do
    project_fixture(
      content: String.duplicate("a", 819) <> "\n\n" <> String.duplicate("b", 180) <> " finalword"
    )

    Chunks.refresh(1)
    assert {[%{passage: %{paragraph: 2}}], false} = Search.search("finalword", 1, 10)
  end

  test "page and heading boundaries are hard limits and a location edit expires the index" do
    first = "第一页 👋🏽\n\n"

    data = %{
      "content_locations" => [
        %{"page" => 1, "offset" => 0},
        %{"page" => 3, "offset" => String.length(first)}
      ]
    }

    book = project_fixture(content: first <> "第三页 uniqueend", attributes: data)
    project_fixture(readme: "# Intro\n\nOverview\n\n## 实现细节\n\n答案 answerword")
    assert :more = Chunks.refresh(1)
    assert :done = Chunks.refresh(4)
    {[hit], false} = Search.search("uniqueend", 1, 10)
    refute Map.has_key?(hit.attributes, "content_locations")
    assert %{page: 3, paragraph: 2, text: "第三页 uniqueend"} = hit.passage
    {[other], false} = Search.search("answerword", 1, 10)
    assert other.passage.chapter == "实现细节"
    assert other.passage.citation.section == "readme"
    refute other.passage.text =~ "Overview"
    assert other.passage.text == "答案 answerword"
    assert other.passage.paragraph == 4
    changed = Repo.update!(change(book, attributes: %{}))
    assert changed.revision == book.revision
    assert {[%{passage: nil}], false} = Search.search("uniqueend", 1, 10)
    assert :done = Chunks.refresh(1)
    assert {[%{passage: %{page: nil}}], false} = Search.search("uniqueend", 1, 10)
  end

  test "restoring an old revision restores the matching PDF locations" do
    loc = %{"content_locations" => [%{"offset" => 0, "page" => 3}]}
    book = project_fixture(content: "ancient edition", attributes: loc)
    other = %{"content_locations" => [%{"offset" => 0, "page" => 13}]}
    updated = Repo.update!(change(book, content: "new edition", attributes: other))
    assert {:ok, _} = Knowledge.restore_version(book.id, book.revision, updated.revision)
    assert :done = Chunks.refresh(1)
    assert {[%{passage: %{page: 3}}], false} = Search.search("ancient", 1, 10)
  end

  test "longest term expansion retains context, supports custom aliases and literal originals" do
    Application.put_env(:singularity, Dictionary, %{"消息队列" => ["MQ"]})
    project_fixture(content: "MQ consumer")
    matching = project_fixture(content: "MQ 重试")
    english = project_fixture(content: "vector database 调优")
    project_fixture(content: "database 调优")
    project_fixture(content: "大语言模型")
    Chunks.refresh(10)

    assert {[%{id: id, passage: %{text: "MQ 重试"}}], false} =
             Search.search("消息队列重试", 1, 10, :lexical)

    assert id == matching.id
    assert {[%{id: id}], false} = Search.search("向量数据库调优", 1, 10, :lexical)
    assert id == english.id
    assert {[%{passage: %{text: "大语言模型"}}], false} = Search.search("LLM", 1, 10)
    assert Dictionary.variants("storage") == []
  end

  test "the highest scoring passage wins once per item, including the tail of long documents" do
    configure(Embeddings)
    item = project_fixture(content: String.duplicate("开", 1680) <> " final passage")
    other = project_fixture(content: "a different source")

    HTTP.Test.expect(__MODULE__, 2, fn req ->
      %{"input" => inputs} = JSON.decode!(req.body)

      data =
        Enum.with_index(inputs, fn t, i ->
          vec =
            cond do
              t == "needle" or t =~ "final passage" -> [1, 0]
              t =~ "different" -> [0.7, 0.3]
              true -> [0.6, 0.4]
            end

          %{index: i, embedding: vec}
        end)

      HTTP.Test.json(%{data: data})
    end)

    assert {:ok, :done} = Embeddings.backfill()
    assert {[top, second], false} = Search.search("needle", 1, 10)
    assert top.id == item.id and second.id == other.id
    assert top.passage.text =~ "final passage"
    assert top.passage.citation.offset > 0
  end

  test "reranking uses one fixed prefix across pages, pins exact titles and rejects bad responses" do
    exact = project_fixture(title: "query")
    for i <- 1..33, do: project_fixture(title: "query item #{i}")
    {all, false} = Search.search("query", 1, 50, :lexical)
    configure(Reranker)

    HTTP.Test.expect(__MODULE__, 3, fn request ->
      assert HTTP.Headers.get(request.headers, "authorization") == "Bearer test-key"

      assert %{"query" => "query", "top_n" => 29, "documents" => docs} =
               JSON.decode!(request.body)

      assert length(docs) == 29
      HTTP.Test.json(%{results: for(i <- 0..28, do: %{index: i, relevance_score: i / 29})})
    end)

    {first, true} = Search.search("query", 1, 10)
    {second, true} = Search.search("query", 2, 10)
    {third, true} = Search.search("query", 3, 10)
    {last, false} = Search.search("query", 4, 10)
    assert hd(first).id == exact.id
    assert tl(first) ++ second ++ third == Enum.reverse(Enum.slice(all, 1, 29))
    assert last == Enum.drop(all, 30)

    for response <- [
          HTTP.Test.response(503, "busy"),
          HTTP.Test.json(%{results: List.duplicate(%{index: 0, relevance_score: 1}, 29)})
        ] do
      HTTP.Test.expect(__MODULE__, fn _ -> response end)
      assert {^all, false} = Search.search("query", 1, 50)
    end

    assert {^all, false} = Search.search("query", 1, 50, :lexical)
  end

  defp configure(mod) do
    Application.put_env(:singularity, mod,
      url: "https://backplane.example.test/v1/test",
      model: "test-model",
      api_key: "test-key",
      adapter: {HTTP.Test, __MODULE__},
      dimensions: 2
    )
  end
end
