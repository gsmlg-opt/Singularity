defmodule Singularity.EmbeddingProfilesTest do
  use Singularity.DataCase, async: false
  use Styx.Testing, repo: Singularity.Repo
  import Singularity.Fixtures

  alias Singularity.{Knowledge, Settings}
  alias Singularity.Knowledge.{Embeddings, EmbeddingProfiles, EmbeddingWorker}

  @url "https://vectors.example.org/v1/embeddings"
  @model %{"provider" => "local", "model" => "tiny", "dimensions" => "2"}
  @api_key "EMBEDDING_LOCAL_API_KEY"

  setup do
    HTTP.Test.verify_on_exit!()
    old_key = System.get_env(@api_key)
    System.put_env(@api_key, "operator-only")

    on_exit(fn ->
      if old_key, do: System.put_env(@api_key, old_key), else: System.delete_env(@api_key)
    end)

    for key <- [Embeddings, EmbeddingProfiles] do
      old = Application.fetch_env(:singularity, key)
      Application.delete_env(:singularity, key)

      on_exit(fn ->
        case old do
          {:ok, v} -> Application.put_env(:singularity, key, v)
          :error -> Application.delete_env(:singularity, key)
        end
      end)
    end

    configure(@url)
    :ok
  end

  defp configure(url) do
    Application.put_env(:singularity, EmbeddingProfiles,
      providers: %{"local" => url},
      adapter: {HTTP.Test, __MODULE__}
    )
  end

  test "operator endpoints are the only possible destinations, saving does not enable disclosure" do
    assert Knowledge.embedding_status().providers == ["local"]

    for bad <- [
          %{"provider" => "elsewhere"},
          %{"dimensions" => 8193},
          %{"dimensions" => "2.0"},
          %{"model" => ""},
          %{"dimensions" => 0}
        ] do
      assert {:error, :invalid_profile} = Knowledge.save_embedding_profile(Map.merge(@model, bad))
    end

    project_fixture(content: "private text")

    assert {:ok, id} =
             Knowledge.save_embedding_profile(Map.put(@model, "url", "https://other.test/"))

    assert {:error, :duplicate} = Knowledge.save_embedding_profile(@model)
    assert {:ok, :done} = Embeddings.backfill()
    assert :disabled = Embeddings.configuration()

    for repr <- [inspect(Knowledge.embedding_status()), Settings.get("embedding_profiles_v1")] do
      refute repr =~ "operator-only"
      refute repr =~ @url
      refute repr =~ "other.test"
    end

    HTTP.Test.expect(__MODULE__, fn request ->
      assert HTTP.Headers.get(request.headers, "authorization") == "Bearer operator-only"
      assert request.url.host == "vectors.example.org"

      assert %{"input" => ["Singularity embedding connection test"], "model" => "tiny"} =
               JSON.decode!(request.body)

      HTTP.Test.json(%{data: [%{index: 0, embedding: [1, 0]}]})
    end)

    assert :ok = Knowledge.test_embedding_profile(id)

    HTTP.Test.expect(__MODULE__, fn _ ->
      HTTP.Test.json(%{data: [%{index: 0, embedding: [1]}]})
    end)

    assert {:error, :invalid_embeddings} = Knowledge.test_embedding_profile(id)
    assert :disabled = Embeddings.configuration()
    assert [] = all_enqueued(worker: EmbeddingWorker)
  end

  test "switching preserves unrelated vectors, reindexing touches only the active model" do
    project_fixture()
    assert {:ok, a} = Knowledge.save_embedding_profile(@model)
    assert {:ok, b} = Knowledge.save_embedding_profile(%{@model | "model" => "alternate"})
    assert {:error, :unavailable} = Knowledge.activate_embedding_profile("bogus")

    for id <- [a, b] do
      assert {:ok, :scheduled} = Knowledge.activate_embedding_profile(id)

      assert %{active: %{id: ^id}, counts: %{indexed: 0} = counts} =
               Knowledge.embedding_status()

      assert counts.unchunked + counts.pending == 1

      HTTP.Test.expect(__MODULE__, fn _ ->
        HTTP.Test.json(%{data: [%{index: 0, embedding: [1, 0]}]})
      end)

      assert {:ok, :done} = Embeddings.backfill()

      assert %{counts: %{indexed: 1, pending: 0, total: 1, retrying: 0}} =
               Knowledge.embedding_status()
    end

    assert_enqueued(worker: EmbeddingWorker, queue: :embeddings)
    assert [_] = all_enqueued(worker: EmbeddingWorker)
    assert {:error, :active_profile} = Knowledge.remove_embedding_profile(b)
    assert {:error, :unavailable} = Knowledge.reindex_embeddings(a)
    assert {:ok, :scheduled} = Knowledge.reindex_embeddings(b)
    assert Knowledge.embedding_status().counts.indexed == 0
    assert {:ok, :scheduled} = Knowledge.activate_embedding_profile(a)
    assert Knowledge.embedding_status().counts.indexed == 1
    assert {:ok, :removed} = Knowledge.remove_embedding_profile(b)
    assert {:ok, :paused} = Knowledge.activate_embedding_profile("off")
    assert :disabled = Embeddings.configuration()
    assert {:ok, :removed} = Knowledge.remove_embedding_profile(a)
  end

  test "a repointed provider cannot receive data without a new authorized profile" do
    assert {:ok, id} = Knowledge.save_embedding_profile(@model)
    assert {:ok, :scheduled} = Knowledge.activate_embedding_profile(id)
    configure("https://another.example.org/v1/embeddings")
    assert :disabled = Embeddings.configuration()
    assert %{active: nil, profiles: [%{available: false}]} = Knowledge.embedding_status()
    assert {:error, :unavailable} = Knowledge.test_embedding_profile(id)
    assert {:error, :unavailable} = Knowledge.activate_embedding_profile(id)

    for url <- [
          "file:///tmp/data",
          "https://user:pass@bad.test",
          @url <> "?key=abc",
          @url <> "#api"
        ] do
      configure(url)
      assert Knowledge.embedding_status().providers == []
    end
  end

  test "the original operator default can be paused and explicitly resumed" do
    Application.put_env(:singularity, Embeddings, url: @url, model: "tiny", dimensions: 2)
    assert Knowledge.embedding_status().active.id == "environment"
    assert {:ok, :paused} = Knowledge.activate_embedding_profile("off")
    assert Embeddings.configuration() == :disabled
    assert {:ok, :scheduled} = Knowledge.activate_embedding_profile("environment")
    assert {:ok, opts} = Embeddings.configuration()
    assert opts[:model] == "tiny"
    assert opts[:dimensions] == 2
  end

  test "full-text disclosure requires operator opt-in even for an already selected model" do
    project_fixture(content: "Private article")
    assert {:ok, id} = Knowledge.save_embedding_profile(@model)
    assert {:ok, :scheduled} = Knowledge.activate_embedding_profile(id)

    HTTP.Test.expect(__MODULE__, fn _ -> vectors(["indexed"]) end)
    assert {:ok, :done} = Embeddings.backfill()

    # Simulate upgrade from an operator-approved excerpt-only deployment.
    assert Application.delete_env(:singularity, :embedding_passages) == :ok
    on_exit(fn -> Application.put_env(:singularity, :embedding_passages, true) end)

    assert %{active: nil, selected: %{id: ^id}, counts: nil, passages: false} =
             Knowledge.embedding_status()

    project_fixture(content: "Another private article")
    assert :disabled = Embeddings.configuration()
    assert {:ok, :done} = Embeddings.backfill()
    assert :unavailable = Embeddings.query_vector("private query")
    assert {:error, :passages_disabled} = Knowledge.activate_embedding_profile(id)
    assert {:error, :passages_disabled} = Knowledge.reindex_embeddings(id)

    HTTP.Test.expect(__MODULE__, fn request ->
      assert %{"input" => ["Singularity embedding connection test"] = inputs} =
               JSON.decode!(request.body)

      vectors(inputs)
    end)

    assert :ok = Knowledge.test_embedding_profile(id)
    assert {:ok, :paused} = Knowledge.activate_embedding_profile("off")
    Application.put_env(:singularity, :embedding_passages, true)
    assert :disabled = Embeddings.configuration()
    assert {:ok, :scheduled} = Knowledge.activate_embedding_profile(id)
    assert %{indexed: 1, unchunked: 1} = Knowledge.embedding_status().counts
  end

  test "indexes the complete text across batches, with metadata and distinct chunk IDs" do
    body = "First page. " <> String.duplicate("red orange ", 1_700) <> "Last page marker."
    item = project_fixture(kind: "document", title: "Long document", content: body)
    activate!()
    owner = self()

    HTTP.Test.expect(__MODULE__, 2, fn request ->
      %{"input" => inputs} = JSON.decode!(request.body)
      send(owner, {:batch, inputs})
      vectors(inputs)
    end)

    assert {:ok, :more} = Embeddings.backfill()
    assert %{indexed: 16, pending: n, unchunked: 0} = Knowledge.embedding_status().counts
    assert n > 0
    assert_receive {:batch, first}

    assert {:ok, :done} = Embeddings.backfill()
    assert_receive {:batch, last}
    inputs = first ++ last

    chunks =
      Repo.query!(
        """
        SELECT c.body FROM knowledge_chunks c
        JOIN knowledge_embeddings e ON e.chunk_id = c.id AND e.item_id = c.item_id
        WHERE c.item_id = $1 ORDER BY c.id
        """,
        [item.id]
      ).rows

    assert length(inputs) == length(chunks)
    assert Enum.any?(inputs, &String.contains?(&1, "Last page marker."))

    for {text, [chunk]} <- Enum.zip(inputs, chunks) do
      assert text =~ item.title
      assert String.ends_with?(text, chunk)
    end

    assert %{indexed: done, pending: 0, total: done, retrying: 0} =
             Knowledge.embedding_status().counts

    assert done == length(inputs)
  end

  test "prepares further items before exhausting the first batch of chunks" do
    for _ <- 1..25, do: project_fixture()
    activate!()
    assert %{unchunked: 25, total: 0} = Knowledge.embedding_status().counts

    HTTP.Test.expect(__MODULE__, 2, fn request ->
      vectors(JSON.decode!(request.body)["input"])
    end)

    assert {:ok, :more} = Embeddings.backfill()
    assert %{unchunked: 1, pending: 8, indexed: 16} = Knowledge.embedding_status().counts
    assert {:ok, :done} = Embeddings.backfill()
    assert %{unchunked: 0, pending: 0, indexed: 25} = Knowledge.embedding_status().counts
  end

  test "discard in-flight vectors when a document is revised and its chunks replaced" do
    item = project_fixture(kind: "document", content: String.duplicate("blue ", 440))
    activate!()

    HTTP.Test.expect(__MODULE__, fn request ->
      %{"input" => inputs} = JSON.decode!(request.body)
      assert length(inputs) > 1
      Repo.update!(change(item, content: "A single new passage"))
      assert :done = Singularity.Knowledge.Chunks.refresh(24)
      vectors(inputs)
    end)

    assert {:ok, :done} = Embeddings.backfill()
    assert %{indexed: 0, pending: 1, total: 1} = Knowledge.embedding_status().counts

    HTTP.Test.expect(__MODULE__, fn request ->
      %{"input" => [input]} = JSON.decode!(request.body)
      assert input =~ "A single new passage"
      vectors([input])
    end)

    assert {:ok, :done} = Embeddings.backfill()
    assert %{indexed: 1, pending: 0} = Knowledge.embedding_status().counts
  end

  test "a pathological combining sequence cannot truncate or block normal chunks" do
    project_fixture(kind: "document", content: "a" <> String.duplicate("\u0301", 33_000))
    project_fixture(kind: "document", content: "normal text")
    activate!()

    HTTP.Test.expect(__MODULE__, fn request ->
      %{"input" => [input]} = JSON.decode!(request.body)
      assert input =~ "normal text"
      vectors([input])
    end)

    assert {:ok, :done} = Embeddings.backfill()
    assert %{indexed: 1, pending: 0, retrying: 1} = Knowledge.embedding_status().counts
  end

  defp activate! do
    assert {:ok, id} = Knowledge.save_embedding_profile(@model)
    assert {:ok, :scheduled} = Knowledge.activate_embedding_profile(id)
  end

  defp vectors(inputs) do
    HTTP.Test.json(%{
      data: Enum.with_index(inputs, fn _, index -> %{index: index, embedding: [1, 0]} end)
    })
  end
end
