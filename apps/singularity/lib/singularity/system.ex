defmodule Singularity.System do
  @moduledoc """
  Local operational status, controlled job retry and data integrity checks.
  Refer to it as Singularity.System to avoid shadowing Elixir's System.
  """
  import Ecto.Query
  alias Singularity.Repo
  alias Singularity.System.{Jobs, Storage, Events}

  @states ~w(available scheduled executing retryable discarded)

  defdelegate retry_job(id), to: Jobs, as: :retry
  defdelegate check_files(), to: Storage, as: :scan
  defdelegate quarantine(key), to: Storage

  def status do
    %{
      version: :singularity |> Application.spec(:vsn) |> to_string(),
      queues: queues(),
      failed_jobs: Jobs.failed(),
      storage: storage(),
      backups: Events.recent()
    }
  end

  defp storage do
    [[items, versions, passages, embeddings, database, indexes]] =
      Repo.query!("""
      SELECT (SELECT count(*) FROM items),
             (SELECT count(*) FROM item_versions),
             (SELECT count(*) FROM knowledge_chunks),
             (SELECT count(*) FROM knowledge_embeddings WHERE coordinates IS NOT NULL),
             pg_size_pretty(pg_database_size(current_database())),
             pg_size_pretty(pg_indexes_size('items') + pg_indexes_size('knowledge_chunks') +
                            pg_indexes_size('knowledge_embeddings'))
      """).rows

    %{
      items: items,
      versions: versions,
      passages: passages,
      embeddings: embeddings,
      database: database,
      indexes: indexes
    }
  end

  defp queues do
    counts =
      Styx.Job
      |> where([j], j.state in ^@states)
      |> group_by([j], [j.queue, j.state])
      |> select([j], {{j.queue, j.state}, count(j.id)})
      |> Repo.all()
      |> Map.new()

    configured =
      :singularity
      |> Application.fetch_env!(Styx)
      |> Keyword.fetch!(:queues)
      |> Enum.map(fn {name, _limit} -> Atom.to_string(name) end)

    names =
      (configured ++ Enum.map(Map.keys(counts), fn {queue, _state} -> queue end))
      |> Enum.uniq()
      |> Enum.sort()

    Enum.map(names, fn name ->
      %{
        name: name,
        available: Map.get(counts, {name, "available"}, 0),
        executing: Map.get(counts, {name, "executing"}, 0),
        scheduled: Map.get(counts, {name, "scheduled"}, 0),
        retryable: Map.get(counts, {name, "retryable"}, 0),
        discarded: Map.get(counts, {name, "discarded"}, 0)
      }
    end)
  end
end
