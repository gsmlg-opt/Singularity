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

      assert %{active: %{id: ^id}, counts: %{indexed: 0, pending: 1}} =
               Knowledge.embedding_status()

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
end
