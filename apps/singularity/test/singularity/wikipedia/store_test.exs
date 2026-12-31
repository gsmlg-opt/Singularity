defmodule Singularity.Wikipedia.StoreTest do
  use Singularity.DataCase, async: false
  alias Singularity.{Backup, Collection, DataDir, Knowledge, Sources}
  alias Singularity.Wikipedia.{Client, Store}
  alias Singularity.Collectors.Wikipedia
  @moduletag :tmp_dir
  @now ~U[2026-12-01 18:00:00Z]

  setup %{tmp_dir: dir} do
    HTTP.Test.verify_on_exit!()
    original = DataDir.root()
    old = Application.fetch_env(:singularity, Client)
    key = "WIKIMEDIA_ENTERPRISE_ACCESS_TOKEN"
    token = System.get_env(key)
    System.put_env(key, "testing")
    Application.put_env(:singularity, Client, adapter: {HTTP.Test, Client}, delay_ms: 0)
    Application.put_env(:singularity, :data_dir, Path.join(dir, "data"))
    File.mkdir_p!(DataDir.root())

    on_exit(fn ->
      Application.put_env(:singularity, :data_dir, original)
      if token, do: System.put_env(key, token), else: System.delete_env(key)

      case old do
        :error -> Application.delete_env(:singularity, Client)
        {:ok, opts} -> Application.put_env(:singularity, Client, opts)
      end
    end)

    :ok
  end

  defp row(id, rev) do
    JSON.encode!(%{
      identifier: id,
      name: "Page #{id}",
      is_part_of: %{identifier: "enwiki"},
      version: %{identifier: rev},
      abstract: "Summary",
      sections: [
        %{
          type: "section",
          name: "History",
          has_parts: [%{type: "paragraph", value: "Pressroom revision#{rev}"}]
        }
      ]
    })
  end

  defp bundle(dir, lines) do
    path = Path.join(dir, "dump.tar.gz")

    :ok =
      :erl_tar.create(String.to_charlist(path), [{~c"enwiki.ndjson", Enum.join(lines, "\n")}], [
        :compressed
      ])

    path
  end

  defp manifest(version, count),
    do: %{version: version, date_modified: "2026-12-01T00:20:00Z", record_count: count}

  defp source() do
    {:ok, source} = Sources.create_source(%{"name" => "Wikipedia", "kind" => "wikipedia"}, @now)
    source
  end

  test "calendar slots handle year end and a leap month without drift" do
    assert Wikipedia.next_run_at(~U[2026-12-01 17:59:59Z]) == @now
    assert Wikipedia.next_run_at(@now) == ~U[2027-01-01 18:00:00Z]
    assert Wikipedia.next_run_at(~U[2028-02-29 20:01:00Z]) == ~U[2028-03-01 18:00:00Z]
    s = source()
    assert {:ok, job} = Collection.enqueue(s.id)
    assert job.queue == "wikimedia"
    assert [%{next_run_at: ~U[2026-12-01 19:00:00Z]}] = Sources.claim_due_sources(@now)
    assert [] = Sources.claim_due_sources(@now)

    assert [%{next_run_at: ~U[2027-01-01 18:00:00Z]}] =
             Sources.claim_due_sources(~U[2026-12-01 19:00:00Z], fn _ ->
               {:ok, %{conflict?: false}}
             end)

    assert {:error, _} = Sources.update_source(s, %{config: %{"namespace" => 1}})
    assert {:ok, paused} = Sources.set_enabled(s, false)
    assert {:error, :unavailable} = Collection.run(paused, @now)
  end

  test "select the greatest revision across COPY batches, reuse unchanged articles, remove and roll back",
       %{tmp_dir: dir} do
    path =
      bundle(
        dir,
        [row(1, 2), row(2, 13)] ++ Enum.map(3..1000, &row(&1, 1)) ++ [row(1, 10), row(2, 9)]
      )

    first = Store.import!(path, manifest("a", 1002))
    assert first.article_count == 1000
    assert Knowledge.wikipedia_article!("1").revision_id == 10
    assert Knowledge.wikipedia_article!(2).revision_id == 13
    assert {[%{page_id: 2}], false} = Knowledge.wikipedia_articles("pressroom revision13", 1)
    path = bundle(dir, [row(1, 10), row(2, 17), row(1001, 1)])
    second = Store.import!(path, manifest("b", 3))
    assert %{added: 1, updated: 1, removed: 998} = second
    assert_raise Ecto.NoResultsError, fn -> Knowledge.wikipedia_article!(3) end

    assert [[1]] =
             Repo.query!(
               "SELECT count(*) FROM wikipedia_articles WHERE page_id=1 AND revision_id=10"
             ).rows

    assert [[0]] = Repo.query!("SELECT count(*) FROM items").rows
    assert :ok = Collection.rollback_wikipedia(first.id)
    assert {:error, :stale} = Collection.rollback_wikipedia(first.id)
    assert Knowledge.wikipedia_article!(3).revision_id == 1
    assert :ok = Collection.rollback_wikipedia(second.id)
    Store.import!(bundle(dir, [row(4, 90)]), manifest("c", 1))
    Store.prune!()
    assert [[2]] = Repo.query!("SELECT count(*) FROM wikipedia_snapshots").rows
    assert [[4]] = Repo.query!("SELECT count(*) FROM wikipedia_articles").rows
  end

  test "corrupt final batch never publishes, retry resumes after a durable checkpoint", %{
    tmp_dir: dir
  } do
    old = Store.import!(bundle(dir, [row(99, 4)]), manifest("original", 1))
    lines = Enum.map(1..1000, &row(&1, 5))
    info = manifest("next", 1001)
    assert_raise ArgumentError, fn -> Store.import!(bundle(dir, lines ++ ["{"]), info) end

    assert [[1000]] =
             Repo.query!("SELECT processed FROM wikipedia_snapshots WHERE state='staging'").rows

    assert Knowledge.wikipedia_status().active.id == old.id
    assert Knowledge.wikipedia_article!(99).revision_id == 4
    assert_raise ArgumentError, fn -> Store.import!(bundle(dir, lines), info) end
    assert Knowledge.wikipedia_status().active.id == old.id

    assert_raise ArgumentError, "Wikipedia checkpoint mismatch", fn ->
      Store.import!(bundle(dir, [row(1, 6) | tl(lines)] ++ [row(1001, 3)]), info)
    end

    assert Knowledge.wikipedia_status().active.id == old.id
    assert %{article_count: 1001} = Store.import!(bundle(dir, lines ++ [row(1001, 3)]), info)
    assert Knowledge.wikipedia_article!(99).revision_id == 5
  end

  test "unpublished revisions from a damaged edition cannot contaminate the next", %{tmp_dir: dir} do
    invalid = String.replace(row(1, 5), "Page 1", "Damaged")
    rows = [invalid | Enum.map(2..1000, &row(&1, 5))] ++ ["{"]

    assert_raise ArgumentError, fn ->
      Store.import!(bundle(dir, rows), manifest("incomplete", 1001))
    end

    assert nil == Knowledge.wikipedia_status().active
    Store.import!(bundle(dir, [row(1, 5)]), manifest("replacement", 1))
    assert %{title: "Page 1"} = Knowledge.wikipedia_article!(1)
  end

  test "pause survives scheduling, blocks queued jobs and resumes with a unique job" do
    s = source()
    Collection.subscribe_download(s.id)
    Repo.update!(Ecto.Changeset.change(s, download: %{"state" => "downloading", "bytes" => 123}))
    assert :ok = Collection.control_download(s.id, :pause)
    assert_received {:download, _}
    assert [] = Sources.claim_due_sources(@now)
    assert {:error, :unavailable} = Collection.enqueue(s.id)
    assert {:error, :unavailable} = Collection.run(s, @now)
    assert %{state: :paused, bytes: 123} = Collection.download_status(s.id)
    assert :ok = Collection.control_download(s.id, :resume)
    assert {:error, :unavailable} = Collection.control_download(s.id, :resume)
    assert [%{queue: "wikimedia"}] = Repo.all(Styx.Job)
    assert {:ok, disabled} = Sources.set_enabled(s, false)
    assert %{state: :paused} = Collection.download_status(s.id)
    assert {:error, :unavailable} = Collection.control_download(s.id, :resume)
    assert {:ok, _} = Sources.set_enabled(disabled, true)
    assert :ok = Collection.control_download(s.id, :resume)
    assert [_] = Repo.all(Styx.Job)
  end

  test "a pending cancellation survives a worker crash and only deletes staging files" do
    s = source()
    file = String.duplicate("a", 64) <> ".tar.gz"
    path = Path.join(DataDir.path!("wikipedia"), file)

    for suffix <- ["", ".part", ".part.meta", ".part.meta.tmp"],
        do: File.write!(path <> suffix, "example")

    Repo.update!(Ecto.Changeset.change(s, download: %{"state" => "cancelling", "file" => file}))
    assert {:error, :unavailable} = Collection.enqueue(s.id)
    assert [] = Sources.claim_due_sources(@now)
    assert :ok = Singularity.Wikipedia.Transfer.recover_cancel()
    assert %{state: :cancelled, bytes: 0} = Collection.download_status(s.id)
    assert [^file] = File.ls!(DataDir.path!("wikipedia"))
    assert {:error, :unavailable} = Collection.run(s, @now)
    assert {:ok, %{queue: "wikimedia"}} = Collection.enqueue(s.id)
    assert %{state: :queued} = Collection.download_status(s.id)
  end

  test "cancel resets the regular calendar and leaves published articles accessible", %{
    tmp_dir: dir
  } do
    s = source()
    Store.import!(bundle(dir, [row(1, 2)]), manifest("old", 1))
    Repo.update!(Ecto.Changeset.change(s, download: %{"state" => "failed"}))
    current = DateTime.utc_now()
    assert :ok = Collection.control_download(s.id, :cancel)
    assert Sources.get_source!(s.id).next_run_at == Wikipedia.next_run_at(current)
    assert %{state: :cancelled} = Collection.download_status(s.id)
    assert Knowledge.wikipedia_article!(1).revision_id == 2
  end

  defp info(manifest) do
    HTTP.Test.expect(Client, fn _ ->
      HTTP.Test.json(Map.put(manifest, :identifier, "enwiki_namespace_0"))
    end)
  end

  defp serve(manifest, bytes) do
    info(manifest)
    headers = [{"etag", ~s("tag")}, {"content-length", to_string(byte_size(bytes))}]
    HTTP.Test.expect(Client, fn _ -> HTTP.Test.response(200, "", headers) end)
    info(manifest)

    HTTP.Test.expect(Client, fn _ ->
      HTTP.Test.response(307, "", [
        {"location", "https://storage.example.org/dump?signature=test"}
      ])
    end)

    HTTP.Test.expect(Client, fn _ -> HTTP.Test.response(200, bytes, headers) end)
  end

  test "collection through signed download, repeat, delayed month, backup and recovery", %{
    tmp_dir: dir
  } do
    Repo.query!("SAVEPOINT before_wiki", [], sandbox_subtransaction: false)
    s = source()
    bytes = File.read!(bundle(dir, [row(1, 1), row(1, 4)]))
    manifest = manifest("dec", 2)
    serve(manifest, bytes)
    obsolete = Path.join(DataDir.path!("wikipedia"), String.duplicate("9", 64) <> ".tar.gz.part")
    File.write!(obsolete, "old bytes")
    File.write!(obsolete <> ".meta", "old checkpoint")

    assert {:ok, %{item_count: 1, duplicate_count: 1, added_count: 1, status: "ok"}} =
             Collection.run(s, @now)

    assert %{state: :complete, bytes: count, total: count, completed_parts: 1} =
             Collection.download_status(s.id)

    assert count == byte_size(bytes)
    assert [_] = File.ls!(DataDir.path!("wikipedia"))
    info(manifest)
    assert {:ok, %{unchanged_count: 1, byte_count: 0}} = Collection.run(s, @now)
    january = ~U[2027-01-01 18:00:00Z]
    Sources.claim_due_sources(january)
    info(manifest)
    assert {:ok, _} = Collection.run(s, january)
    assert Sources.get_source!(s.id).next_run_at == ~U[2027-01-02 00:00:00Z]
    path = Path.join(dir, "backup")
    assert {:ok, counts} = Backup.create(path)
    assert {:ok, ^counts} = Backup.verify(path)
    Repo.query!("ROLLBACK TO SAVEPOINT before_wiki", [], sandbox_subtransaction: false)
    Application.put_env(:singularity, :data_dir, Path.join(dir, "output"))
    assert {:ok, ^counts} = Backup.restore(path)
    assert Knowledge.wikipedia_article!(1).revision_id == 4
    assert {[%{page_id: 1}], false} = Knowledge.wikipedia_articles("pressroom", 1)
  end
end
