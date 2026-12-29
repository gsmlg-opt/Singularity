defmodule Singularity.HybridSearchTest do
  use Singularity.DataCase, async: false

  import Singularity.Fixtures

  alias Singularity.Knowledge.{EmbeddingWorker, Embeddings, Search}

  @settings [
    url: "https://vectors.example.test/v1/embeddings",
    model: "local-model",
    dimensions: 2,
    api_key: "fixture-key",
    adapter: {HTTP.Test, __MODULE__}
  ]

  setup do
    HTTP.Test.verify_on_exit!()
    original = Application.fetch_env(:singularity, Embeddings)

    on_exit(fn ->
      case original do
        {:ok, opts} -> Application.put_env(:singularity, Embeddings, opts)
        :error -> Application.delete_env(:singularity, Embeddings)
      end
    end)

    configure()
    :ok
  end

  defp configure(overrides \\ []) do
    Application.put_env(:singularity, Embeddings, Keyword.merge(@settings, overrides))
  end

  defp vector_response(vectors) do
    data =
      vectors
      |> Enum.with_index(fn vector, index -> %{index: index, embedding: vector} end)
      |> Enum.reverse()

    HTTP.Test.json(%{data: data})
  end

  defp expect_vectors(vectors, count \\ 1) do
    HTTP.Test.expect(__MODULE__, count, fn request ->
      assert request.url.path == "/v1/embeddings"
      assert HTTP.Headers.get(request.headers, "authorization") == "Bearer fixture-key"

      assert %{"model" => "local-model", "input" => texts} = JSON.decode!(request.body)
      assert length(texts) == length(vectors)
      vector_response(vectors)
    end)
  end

  defp ids(query, page \\ 1, size \\ 30, mode \\ :hybrid) do
    {rows, more?} = Search.search(query, page, size, mode)
    {Enum.map(rows, & &1.id), more?}
  end

  defp embeddings do
    Repo.query!("SELECT item_id, coordinates FROM knowledge_embeddings ORDER BY item_id").rows
  end

  test "searches Han bigrams, mixed scripts, author and ISBN across item kinds" do
    book =
      project_fixture(
        kind: "published_book",
        title: "系统原理",
        external_id: "book-id",
        content: "实现高性能Elixir网络协议栈",
        attributes: %{"author" => "王小明", "isbn" => "978-0-306-40615-7"}
      )

    article = project_fixture(kind: "article", content: "这是一个网络，协议层的示例。")
    project_fixture(kind: "document", content: "网的另一层是络，协与议")

    for query <- ["Elixir网络协议", "高性能 王小明", "9780306406157", "小明 协议栈", "栈"] do
      assert ids(query) == {[book.id], false}
    end

    assert ids("网络 协议") == {[article.id, book.id], false}
    assert ids("网络协议") == {[book.id], false}
    assert ids("  ") == {[], false}

    Repo.update!(change(book, content: "数据库迁移"))
    assert ids("协议栈") == {[], false}
    assert ids("数据库") == {[book.id], false}
  end

  test "keeps literal wildcard handling and mixed repository path plus README queries" do
    project =
      project_fixture(
        title: "Custom title",
        external_id: "github.com/acme/tool",
        summary: "100%_safe",
        readme: "运输层说明"
      )

    project_fixture(title: "100XXsafe", readme: "运输层")

    assert ids("acme/tool 运输") == {[project.id], false}
    assert ids("%_") == {[project.id], false}
    assert ids("100%_safe") == {[project.id], false}
  end

  test "works offline by default and never creates placeholder jobs for items" do
    Application.delete_env(:singularity, Embeddings)
    book = project_fixture(title: "offline")
    assert :ok = EmbeddingWorker.perform(%{})
    assert ids("offline") == {[book.id], false}
    assert embeddings() == []
  end

  test "fuses ranks, preserves exact matches and paginates without duplicates" do
    exact = project_fixture(title: "eclipse")
    literal = project_fixture(summary: "eclipse")
    both = project_fixture(readme: "eclipse")
    related = project_fixture(title: "lunar transit")
    expect_vectors([[0, 2], [0, 4], [1, 0.2], [4, 0]])
    assert :ok = EmbeddingWorker.perform(%{})
    assert :ok = EmbeddingWorker.perform(%{})
    assert List.last(embeddings()) == [related.id, [1.0, 0.0]]

    assert ids("eclipse", 1, 30, :lexical) == {[exact.id, literal.id, both.id], false}
    expect_vectors([[5, 0]], 2)
    assert ids("eclipse", 1, 2) == {[exact.id, both.id], true}
    assert ids("eclipse", 2, 2) == {[related.id, literal.id], false}
  end

  test "isolates model, endpoint and dimension changes and drops stale vectors" do
    item = project_fixture(title: "old book")
    expect_vectors([[3, 4]])
    assert {:ok, :done} = Embeddings.backfill()
    assert length(embeddings()) == 1

    for settings <- [[model: "other"], [dimensions: 3], [url: "http://local.test/other"]] do
      configure(settings)
      assert ids("unrelated") == {[], false}
    end

    configure(dimensions: 3)
    expect_vectors([[0, 0, 1]])
    assert {:ok, :done} = Embeddings.backfill()
    assert length(embeddings()) == 2

    item = Repo.update!(change(item, attributes: %{"stars" => 90}))
    assert length(embeddings()) == 2
    item = Repo.update!(change(item, attributes: %{"author" => "new author"}))
    assert embeddings() == []

    expect_vectors([[0, 1, 0]])
    assert {:ok, :done} = Embeddings.backfill()
    assert length(embeddings()) == 1
    Repo.delete!(item)
    assert embeddings() == []
  end

  test "an edit during an in-flight request cannot publish a stale vector" do
    item = project_fixture()

    HTTP.Test.expect(__MODULE__, fn _request ->
      Repo.update!(change(item, title: "changed while embedding"))
      vector_response([[1, 0]])
    end)

    assert {:ok, :done} = Embeddings.backfill()
    assert embeddings() == []
    expect_vectors([[0, 1]])
    assert {:ok, :done} = Embeddings.backfill()
    assert embeddings() == [[item.id, [0.0, 1.0]]]
  end

  test "defers invalid batches, indexes new items and retries due failures" do
    first = project_fixture()
    second = project_fixture()

    HTTP.Test.expect(__MODULE__, fn _request ->
      HTTP.Test.json(%{data: [%{index: 0, embedding: [1, 0]}, %{index: 0, embedding: [0, 1]}]})
    end)

    assert {:error, :invalid_embeddings} = Embeddings.backfill()
    assert embeddings() == [[first.id, nil], [second.id, nil]]
    assert {:ok, :done} = Embeddings.backfill()
    third = project_fixture()
    expect_vectors([[1, 0]])
    assert {:ok, :done} = Embeddings.backfill()
    assert List.last(embeddings()) == [third.id, [1.0, 0.0]]

    Repo.query!(
      "UPDATE knowledge_embeddings SET retry_at = '2000-01-01' WHERE coordinates IS NULL"
    )

    expect_vectors([[0, 1]], 2)
    assert {:ok, :more} = Embeddings.backfill()
    assert {:ok, :more} = Embeddings.backfill()
    assert {:ok, :done} = Embeddings.backfill()
    assert Enum.all?(embeddings(), fn [_id, coords] -> is_list(coords) end)
  end

  test "provider failures and malformed query vectors fall back to lexical results" do
    book = project_fixture(title: "fallback")
    expect_vectors([[1, 0]])
    assert {:ok, :done} = Embeddings.backfill()

    for result <- [
          HTTP.Test.transport_error(:econnrefused),
          HTTP.Test.response(429, "slow down"),
          HTTP.Test.response(200, "bad JSON"),
          vector_response([[1]]),
          vector_response([[1, "invalid"]]),
          vector_response([[0, 0]]),
          HTTP.Test.json(%{model: "other", data: [%{index: 0, embedding: [1, 0]}]})
        ] do
      HTTP.Test.expect(__MODULE__, fn _request -> result end)
      assert ids("fallback") == {[book.id], false}
    end
  end

  test "each execution issues just one bounded batch and drains the backlog" do
    for _ <- 1..17, do: project_fixture()
    expect_vectors(List.duplicate([1, 2], 16))
    assert {:snooze, 1} = EmbeddingWorker.perform(%{})
    assert length(embeddings()) == 16
    expect_vectors([[0, 1]])
    assert :ok = EmbeddingWorker.perform(%{})
    assert length(embeddings()) == 17
  end
end
