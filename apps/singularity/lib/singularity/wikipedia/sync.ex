defmodule Singularity.Wikipedia.Sync do
  @moduledoc "One monthly inventory, with the previous edition kept online until publication."
  import Ecto.Query
  alias Singularity.{Collection, DataDir, Repo}
  alias Singularity.Collection.FetchRun
  alias Singularity.Sources.Source
  alias Singularity.Wikipedia.{Store, Client, Transfer}

  def run(source, now) do
    case Store.exclusive(fn ->
           try do
             start(source.id, now)
           after
             Transfer.finish_cancel(source.id)
           end
         end) do
      {:error, :busy} -> {:error, :unavailable}
      outcome -> outcome
    end
  end

  defp start(id, now) do
    case Repo.get(Source, id) do
      %Source{download: %{"state" => state}}
      when state in ["paused", "cancelled", "cancelling"] ->
        {:error, :unavailable}

      %Source{enabled: true, kind: "wikipedia", config: config} when config == %{} ->
        from(r in FetchRun, where: r.source_id == ^id and r.status == "running")
        |> Repo.update_all(
          set: [status: "failed", finished_at: now, error: "Interrupted snapshot"]
        )

        run =
          %FetchRun{source_id: id, started_at: now, status: "running", mode: "snapshot"}
          |> Repo.insert!()
          |> Collection.broadcast()

        case collect(run) do
          {:ok, counters} ->
            finish(run, [status: "ok"] ++ counters)

          {:error, reason} ->
            reason = Transfer.failed(id, reason)
            unless reason in [:paused, :cancelled, :source_disabled], do: retry(id, now)

            status =
              if reason in [:paused, :cancelled], do: Atom.to_string(reason), else: "failed"

            case finish(run, status: status, error: if(status == "failed", do: message(reason))) do
              {:ok, failed} -> {:error, reason, failed}
              unavailable -> unavailable
            end
        end

      _ ->
        {:error, :unavailable}
    end
  end

  defp finish(run, attrs) do
    attrs = Keyword.put(attrs, :finished_at, DateTime.truncate(DateTime.utc_now(), :second))

    case Repo.update_all(from(r in FetchRun, where: r.id == ^run.id, select: r), set: attrs) do
      {1, [saved]} -> {:ok, Collection.broadcast(saved)}
      _ -> {:error, :unavailable}
    end
  end

  defp collect(run) do
    with {:ok, token} <- Client.session(),
         {:ok, info} <- Client.info(token) do
      generations = Store.generations()
      known = Enum.find_value(generations, fn {_, s} -> if s.version == info.version, do: s end)

      cond do
        known ->
          Transfer.unchanged(run.source_id)
          # A manual rollback remains effective while this is the latest bundle.
          if stale_month?(info, run.started_at), do: retry(run.source_id, run.started_at)
          {:ok, [item_count: known.article_count, unchanged_count: known.article_count]}

        older?(info, generations) ->
          {:error, :stale_snapshot}

        true ->
          path = Path.join(DataDir.path!("wikipedia"), filename(info.version))

          with :ok <- Transfer.fetch(run.source_id, info, path, token) do
            snapshot = Store.load!(path, info, &progress!(run, &1))
            bytes = File.stat!(path).size
            cleanup()
            if stale_month?(info, run.started_at), do: retry(run.source_id, run.started_at)

            {:ok,
             [
               item_count: snapshot.article_count,
               byte_count: bytes,
               duplicate_count: info.record_count - snapshot.article_count,
               added_count: snapshot.added,
               updated_count: snapshot.updated,
               removed_count: snapshot.removed,
               unchanged_count: snapshot.article_count - snapshot.added - snapshot.updated
             ]}
          end
      end
    end
  rescue
    _ in [ErlangError, ArgumentError] -> {:error, :invalid_snapshot}
    _ in File.Error -> {:error, :snapshot_storage}
    _ -> {:error, :snapshot_import_failed}
  catch
    :throw, :disabled -> {:error, :source_disabled}
  end

  defp progress!(run, processed) do
    source = Repo.one(from s in Source, where: s.id == ^run.source_id, lock: "FOR SHARE")
    unless match?(%Source{enabled: true, kind: "wikipedia"}, source), do: throw(:disabled)
    Repo.update_all(from(r in FetchRun, where: r.id == ^run.id), set: [item_count: processed])
    :ok
  end

  defp filename(version) do
    Base.encode16(:crypto.hash(:sha256, version), case: :lower) <> ".tar.gz"
  end

  defp cleanup do
    Store.prune!()
    dir = DataDir.path!("wikipedia")
    keep = for {_, s} <- Store.generations(), do: filename(s.version)

    for name <- File.ls!(dir),
        name not in keep,
        Regex.match?(~r/\A[0-9a-f]{64}\.tar\.gz(?:\.part(?:\.meta(?:\.tmp)?)?)?\z/, name) do
      File.rm(Path.join(dir, name))
    end
  rescue
    _ ->
      require Logger
      Logger.warning("Wikipedia retention cleanup deferred until the next snapshot")
  end

  defp older?(info, generations) do
    {:ok, incoming, _} = DateTime.from_iso8601(info.date_modified)

    Enum.any?(generations, fn {_, snapshot} ->
      {:ok, date, _} = DateTime.from_iso8601(snapshot.date_modified)
      DateTime.before?(incoming, date)
    end)
  end

  defp stale_month?(info, now) do
    {:ok, modified, _} = DateTime.from_iso8601(info.date_modified)

    DateTime.before?(
      modified,
      DateTime.new!(Date.beginning_of_month(DateTime.to_date(now)), ~T[00:00:00])
    )
  end

  # Cover delayed publishing, downtime and exhausted queue retries. Do not
  # displace an earlier regular schedule or busy-loop a paused source.
  defp retry(id, now) do
    due = DateTime.add(now, 6, :hour)

    Repo.update_all(from(s in Source, where: s.id == ^id and s.next_run_at > ^due),
      set: [next_run_at: due]
    )
  end

  defp message(:insufficient_disk_space),
    do: "Not enough free disk space for the remaining snapshot bytes"

  defp message(:disk_space_unknown), do: "Could not check the download volume with df"
  defp message(:enospc), do: "The download volume is full"
  defp message(:wikipedia_not_configured), do: "Configure Wikimedia Enterprise credentials"
  defp message(:wikipedia_unauthorized), do: "Wikimedia Enterprise authentication failed"
  defp message(:invalid_snapshot), do: "Invalid or incomplete English Wikipedia snapshot"
  defp message(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp message(_), do: "Wikipedia collection failed"
end
