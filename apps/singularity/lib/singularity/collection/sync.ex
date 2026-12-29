defmodule Singularity.Collection.Sync do
  @moduledoc "A page is the unit of progress. No connection is held across the HTTP request."
  import Ecto.Query
  alias Singularity.{Collection, Collector, Knowledge, Repo}
  alias Singularity.Collection.{Archive, FetchRun}
  alias Singularity.Collector.{Page, Result}
  alias Singularity.Knowledge.Item
  alias Singularity.Sources.Source

  @max_pages 10_000
  @max_page 16 * 1024 * 1024

  def status(id) do
    source = Repo.get!(Source, id)
    current = active(id)
    last = Archive.last_success(id, scope(source))
    {pages, bytes} = Archive.totals(id)

    %{
      supported: supported?(source),
      paused: not source.enabled,
      pending: current != nil,
      mode: current && current.mode,
      pages: if(current, do: current.page_count, else: 0),
      archived_pages: pages,
      archived_bytes: bytes,
      last_success_at: last && last.finished_at
    }
  end

  def replayable?(run_id) do
    with %FetchRun{source_id: id, replayable: true} <- Repo.get(FetchRun, run_id),
         %Source{enabled: true} = source <- Repo.get(Source, id),
         nil <- active(id),
         %FetchRun{id: ^run_id} <- Archive.last_success(id, scope(source)) do
      supported?(source)
    else
      _ -> false
    end
  end

  def request(id, action, replay_id \\ nil) when action in [:backfill, :restart, :replay] do
    Repo.transaction(fn ->
      source = lock_source(id)
      unless source && source.enabled && supported?(source), do: Repo.rollback(:unavailable)
      current = active(id)

      cond do
        action == :restart and current ->
          abandon(current)

        action == :restart ->
          Repo.rollback(:no_checkpoint)

        current ->
          Repo.rollback(:already_active)

        action == :replay and
            (not is_integer(replay_id) or not replayable?(replay_id) or
               Repo.get!(FetchRun, replay_id).source_id != id) ->
          Repo.rollback(:invalid_replay)

        true ->
          :ok
      end

      new_run(source, clock(), if(action == :replay, do: "replay", else: "backfill"), replay_id)

      case Collection.enqueue(id) do
        {:ok, %{conflict?: true, state: "executing"}} -> Repo.rollback(:already_active)
        {:ok, job} -> job
        {:error, _} -> Repo.rollback(:queue_error)
      end
    end)
  end

  def step(source, module, now) do
    with {:ok, run} <- prepare(source, now) do
      Collection.broadcast(run)
      outcome = process(source, module, now, run)

      case outcome do
        {:ok, saved} ->
          Collection.broadcast(saved)
          if saved.pending, do: {:more, saved}, else: {:ok, saved}

        {:error, reason} ->
          failed(run, reason)
      end
    end
  end

  defp prepare(source, now) do
    Repo.transaction(fn ->
      fresh = lock_source(source.id)

      unless fresh && fresh.enabled && scope(fresh) == scope(source),
        do: Repo.rollback(:unavailable)

      case active(source.id) do
        nil ->
          new_run(source, now)

        run ->
          cond do
            run.scope != scope(source) ->
              abandon(run)
              new_run(source, now)

            run.status == "failed" ->
              update!(run, status: "running", error: nil, finished_at: nil)

            true ->
              run
          end
      end
    end)
  end

  defp process(source, module, now, run) do
    # An offline reparse belongs to the original observation period.
    effective_at =
      if run.mode == "replay",
        do: Repo.get!(FetchRun, run.replay_from).started_at,
        else: run.started_at

    with {:ok, %Page{body: body} = page, cached} <- fetch(module, source.config, now, run),
         :ok <- validate_body(body),
         {:ok, %Result{} = result, next} <-
           module.parse_page(source.config, effective_at, run.cursor, body),
         :ok <- validate_cursor(run, next),
         :ok <- validate_end(run, result, next) do
      Repo.transaction(
        fn ->
          check_current!(run)
          {unique, duplicates} = deduplicate(result.entries, run.id)
          entries = if run.mode == "replay", do: protect_newer(unique, effective_at), else: unique
          record = Archive.store!(run, page, cached, length(entries))
          finished = is_nil(next)
          skipped = run.skipped_count + result.skipped
          duplicate_count = run.duplicate_count + duplicates
          complete = finished and result.complete and skipped == 0 and duplicate_count == 0
          batch = %{result | complete: complete, entries: entries}

          {:ok, counts} =
            Knowledge.record_page(
              source,
              batch,
              effective_at,
              run.id,
              record.id,
              run.mode == "replay"
            )

          update!(run,
            status: if(finished, do: "ok", else: "running"),
            pending: not finished,
            cursor: next,
            finished_at: if(finished, do: clock()),
            replayable: finished and run.mode != "replay",
            item_count: run.item_count + counts.count,
            page_count: run.page_count + 1,
            byte_count: run.byte_count + byte_size(body),
            unchanged_count:
              run.unchanged_count + if(cached and run.mode != "replay", do: 1, else: 0),
            duplicate_count: duplicate_count,
            skipped_count: skipped + length(unique) - length(entries),
            added_count: run.added_count + counts.added,
            updated_count: run.updated_count + counts.updated,
            removed_count: run.removed_count + counts.removed
          )
        end,
        timeout: 120_000
      )
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_page}
    end
  rescue
    exception -> {:error, {:exception, exception.__struct__}}
  end

  defp fetch(_, _, _, %{mode: "replay"} = run), do: Archive.from_replay(run)

  defp fetch(module, config, now, run) do
    previous = Archive.cached(run)
    validators = if previous, do: previous.validators, else: %{}

    case module.fetch_page(config, now, run.cursor, validators) do
      {:ok, page} -> {:ok, page, false}
      :not_modified when map_size(validators) > 0 -> Archive.read(previous)
      :not_modified -> {:error, :uncached_response}
      {:error, _} = error -> error
    end
  end

  defp validate_body(body) when is_binary(body) and byte_size(body) <= @max_page, do: :ok
  defp validate_body(_), do: {:error, :page_too_large}

  defp validate_cursor(_, nil), do: :ok

  defp validate_cursor(run, cursor) when is_map(cursor) do
    encoded = JSON.encode!(cursor)

    cond do
      byte_size(encoded) > 8192 or JSON.decode!(encoded) != cursor -> {:error, :invalid_cursor}
      run.page_count + 1 >= @max_pages -> {:error, :too_many_pages}
      cursor == run.cursor or Archive.seen?(run.id, cursor) -> {:error, :cursor_loop}
      true -> :ok
    end
  end

  defp validate_cursor(_, _), do: {:error, :invalid_cursor}

  defp validate_end(%{item_count: 0}, %{entries: []}, nil), do: {:error, :no_entries}

  defp validate_end(%{mode: "replay"} = run, _, nil) do
    if Repo.get!(FetchRun, run.replay_from).page_count == run.page_count + 1,
      do: :ok,
      else: {:error, :archive_cursor_mismatch}
  end

  defp validate_end(_, _, _), do: :ok

  defp deduplicate(entries, run_id) do
    keys = Enum.map(entries, & &1.external_id)

    seen =
      Repo.all(
        from m in "collection_members",
          join: i in Item,
          on: i.id == m.item_id,
          where: m.fetch_run_id == ^run_id and i.external_id in ^keys,
          select: {i.kind, i.external_id}
      )
      |> MapSet.new()

    key = &{&1.item_kind, &1.external_id}
    unique = entries |> Enum.uniq_by(key) |> Enum.reject(&MapSet.member?(seen, key.(&1)))
    {unique, length(entries) - length(unique)}
  end

  defp protect_newer(entries, at) do
    keys = Enum.map(entries, & &1.external_id)

    protected =
      Repo.all(
        from i in Item,
          where: i.external_id in ^keys and i.last_seen_at > ^at,
          select: {i.kind, i.external_id}
      )
      |> MapSet.new()

    Enum.reject(entries, &MapSet.member?(protected, {&1.item_kind, &1.external_id}))
  end

  defp failed(run, reason) do
    changes = [status: "failed", error: safe_error(reason), finished_at: clock()]

    case Repo.transaction(fn ->
           check_current!(run)
           update!(run, changes)
         end) do
      {:ok, saved} -> {:error, reason, Collection.broadcast(saved)}
      _ -> {:error, :unavailable}
    end
  end

  defp safe_error({:http_status, status}) when is_integer(status), do: "HTTP #{status}"

  defp safe_error({:rate_limited, seconds}) when is_integer(seconds),
    do: "Rate limited for #{seconds} seconds"

  defp safe_error(reason) when is_atom(reason), do: Collection.format_error(reason)
  defp safe_error(_), do: "Failed to retrieve or process the source"

  defp check_current!(run) do
    source = lock_source(run.source_id)
    current = active(run.source_id)

    unless source && source.enabled && scope(source) == run.scope && current &&
             current.id == run.id && current.page_count == run.page_count,
           do: Repo.rollback(:superseded)
  end

  defp new_run(source, now, mode \\ "sync", replay \\ nil) do
    Repo.insert!(%FetchRun{
      source_id: source.id,
      status: "running",
      mode: mode,
      pending: true,
      scope: scope(source),
      cursor: %{},
      replay_from: replay,
      started_at: now
    })
  end

  defp abandon(run),
    do: update!(run, pending: false, status: "failed", error: "Restarted", finished_at: clock())

  defp clock, do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp update!(run, changes), do: Repo.update!(Ecto.Changeset.change(run, changes), log: false)
  defp active(id), do: Repo.get_by(FetchRun, source_id: id, pending: true)
  defp scope(source), do: Archive.key({source.kind, source.config})
  defp lock_source(id), do: Repo.one(from s in Source, where: s.id == ^id, lock: "FOR UPDATE")

  defp supported?(source) do
    case Collector.fetch_module(source.kind) do
      {:ok, module} -> Collector.paged?(module)
      :error -> false
    end
  end
end
