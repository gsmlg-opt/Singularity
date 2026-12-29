defmodule Singularity.CollectionSyncTest do
  use Singularity.DataCase, async: false
  use Styx.Testing, repo: Singularity.Repo
  import Singularity.Fixtures
  alias Singularity.{Collection, Sources}
  alias Singularity.Collection.{Archive, CollectSourceWorker, FetchRun}
  alias Singularity.Collector.{Entry, Page, Result}
  alias Singularity.Knowledge.Item

  defmodule Adapter do
    @behaviour Singularity.Collector
    def kind, do: "test_pages"
    def label, do: "Pages"
    def config_fields, do: []
    def default_interval_minutes, do: 30
    def validate_config(map), do: {:ok, map}

    def fetch_page(config, _, cursor, validators) do
      send(self(), {:request, config, cursor, validators})
      Process.get(:page_fetch).()
    end

    def parse_page(_, _, _, body) do
      case JSON.decode(body) do
        {:ok, %{"rows" => keys} = data} ->
          entries =
            Enum.map(keys, fn key ->
              %Entry{
                item_kind: "test_record",
                title: key,
                external_id: key,
                url: "https://example.org/#{key}",
                content: "Entry #{key}"
              }
            end)

          {:ok,
           %Result{period: "p", entries: entries, complete: true, skipped: data["skipped"] || 0},
           data["next"]}

        _ ->
          {:error, :invalid_response}
      end
    end
  end

  setup do
    original = Application.fetch_env!(:singularity, :collectors)
    Application.put_env(:singularity, :collectors, [Adapter | original])
    on_exit(fn -> Application.put_env(:singularity, :collectors, original) end)
    %{source: source_fixture(kind: Adapter.kind())}
  end

  defp page(keys, next \\ nil, skipped \\ 0) do
    bytes = JSON.encode!(%{rows: keys, next: next, skipped: skipped})

    Process.put(:page_fetch, fn ->
      {:ok, %Page{body: bytes, validators: %{"etag" => "v1", "authorization" => "not persisted"}}}
    end)

    bytes
  end

  defp kept(id) do
    Repo.query!(
      "SELECT external_id FROM items i JOIN item_sources s ON i.id=s.item_id WHERE s.source_id=$1 AND s.removed_at IS NULL ORDER BY external_id",
      [id]
    ).rows
    |> List.flatten()
  end

  test "the manual Mix task queues subsequent pages at the saved cursor", %{source: s} do
    page(["first"], %{"page" => 2})

    assert ExUnit.CaptureIO.capture_io(fn ->
             Mix.Tasks.Singularity.Collect.run([to_string(s.id)])
           end) =~ "queued continuation"

    assert_enqueued(worker: CollectSourceWorker, args: %{source_id: s.id}, queue: :collect)
    assert_received {:request, _, %{}, %{}}
    page(["second"])
    assert :ok = perform_job(CollectSourceWorker, %{source_id: s.id})
    assert_received {:request, _, %{"page" => 2}, %{}}
    assert [%{status: "ok", page_count: 2, item_count: 2}] = Collection.list_runs(s.id)
  end

  test "failed page retains its cursor, atomic commits and final reconciliation span pages", %{
    source: s
  } do
    page(~w(first old))
    assert {:ok, %{added_count: 2}} = Collection.run(s)
    page(~w(first), %{"p" => 2})
    assert {:snooze, 1} = perform_job(CollectSourceWorker, %{source_id: s.id})
    assert kept(s.id) == ~w(first old)
    Process.put(:page_fetch, fn -> {:error, {:rate_limited, 44}} end)
    assert {:snooze, 44} = perform_job(CollectSourceWorker, %{source_id: s.id})
    assert_received {:request, _, %{"p" => 2}, %{}}
    assert %{pending: true, pages: 1} = Collection.sync_status(s.id)
    [failed | _] = Collection.list_runs(s.id)
    assert failed.status == "failed"
    assert {:error, :already_active} = Collection.backfill(s.id)
    page(~w(final))
    assert {:ok, done} = Collection.run(s)
    assert_received {:request, _, %{"p" => 2}, %{}}
    assert done.id == failed.id
    assert {done.status, done.item_count, done.added_count, done.removed_count} == {"ok", 2, 1, 1}
    assert kept(s.id) == ~w(final first)
    assert Repo.get_by!(Item, external_id: "final").content == "Entry final"
    assert [%{position: 1}, %{position: 2}] = Collection.archive_pages(done.id)
    assert %{pending: false, archived_pages: 3} = Collection.sync_status(s.id)
  end

  test "cached bodies retain pagination, are deduplicated and replay is offline", %{source: s} do
    page(["a"], %{"p" => 2})
    assert {:more, _} = Collection.run(s)
    page(["b"])
    assert {:ok, old} = Collection.run(s)
    Process.put(:page_fetch, fn -> :not_modified end)
    assert {:more, _} = Collection.run(s)
    assert_received {:request, _, cursor, %{"etag" => "v1"}}
    assert cursor == %{}
    assert {:ok, run} = Collection.run(s)
    assert run.unchanged_count == 2
    assert Repo.aggregate(Archive.Body, :count) == 2
    refute Collection.replayable?(old.id)
    assert Collection.replayable?(run.id)
    assert {:error, :invalid_replay} = Collection.replay(s.id, old.id)
    Process.put(:page_fetch, fn -> raise "replay issued an HTTP request" end)
    assert {:ok, _} = Collection.replay(s.id, run.id)
    assert {:more, _} = Collection.run(s)
    assert {:ok, %{mode: "replay", page_count: 2, removed_count: 0}} = Collection.run(s)
    assert Repo.aggregate(Archive.Body, :count) == 2
    assert Repo.aggregate(Archive.Record, :count) == 6
    assert Repo.aggregate(Item, :count) == 2
  end

  test "duplicates, skipped entries and empty inventories cannot remove items", %{source: s} do
    page(~w(one two))
    assert {:ok, _} = Collection.run(s)
    page(~w(one one), %{"p" => 2})
    assert {:more, _} = Collection.run(s)
    page(["one"])
    assert {:ok, %{duplicate_count: 2, item_count: 1, removed_count: 0}} = Collection.run(s)
    page([], %{"cursor" => "next"}, 1)
    assert {:more, _} = Collection.run(s)
    page(["one"])
    assert {:ok, %{skipped_count: 1, removed_count: 0}} = Collection.run(s)
    page([])
    assert {:error, :no_entries, _} = Collection.run(s)
    assert kept(s.id) == ~w(one two)
  end

  test "restart resets a looping checkpoint, ignores validators and cannot run while disabled", %{
    source: s
  } do
    page(["a"])
    assert {:ok, _} = Collection.run(s)
    assert_received {:request, _, _, _}
    page(["b"], %{})
    assert {:error, :cursor_loop, %{page_count: 0}} = Collection.run(s)
    assert_received {:request, _, _, %{"etag" => "v1"}}
    assert Repo.aggregate(Archive.Record, :count) == 1
    {:ok, paused} = Sources.set_enabled(s, false)
    assert {:error, :unavailable} = Collection.restart(s.id)
    assert {:error, :unavailable} = Collection.run(s)
    {:ok, _} = Sources.set_enabled(paused, true)
    assert {:ok, _} = Collection.restart(s.id)
    page(["c"])
    assert {:ok, %{mode: "backfill"}} = Collection.run(s)
    assert_received {:request, _, cursor, validators}
    assert cursor == %{} and validators == %{}
    assert Repo.aggregate(FetchRun, :count) == 3
  end

  test "a stale response cannot commit after reconfiguration", %{source: s} do
    Process.put(:page_fetch, fn ->
      Sources.update_source(s, %{"config" => %{"user" => "changed"}})
      {:ok, %Page{body: JSON.encode!(%{rows: ["old"]})}}
    end)

    assert {:error, :unavailable} = Collection.run(s)
    assert Repo.aggregate(Archive.Record, :count) == 0
    assert Repo.aggregate(Item, :count) == 0
    page(["current"])
    assert {:ok, _} = Collection.run(Sources.get_source!(s.id))
    assert kept(s.id) == ["current"]
  end

  test "one raw object can serve two sources and is removed only with its last reference", %{
    source: s
  } do
    other = source_fixture(kind: Adapter.kind())
    page(["a"])
    assert {:ok, run} = Collection.run(s)
    assert {:ok, _} = Collection.run(other)
    assert Repo.aggregate(Archive.Body, :count) == 1
    assert Repo.aggregate(Item, :count) == 1
    assert {:error, :invalid_replay} = Collection.replay(other.id, run.id)
    Sources.delete_source(s)
    assert Repo.aggregate(Archive.Body, :count) == 1
    Sources.delete_source(other)
    assert Repo.aggregate(Archive.Body, :count) == 0
  end
end
