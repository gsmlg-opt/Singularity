defmodule Singularity.Collection.CollectSourceWorker do
  # The queue is chosen per source type when enqueued (`Collection.enqueue/1`).
  use Styx.Worker,
    queue: :collect,
    max_attempts: 3,
    unique: [keys: [:source_id], states: :incomplete, period: :infinity]

  alias Singularity.{Collection, Sources}

  @impl Styx.Worker
  def perform(%Styx.Job{args: %{"source_id" => source_id}} = job) do
    case Sources.get_source(source_id) do
      %{enabled: true} = source ->
        case collect(source, job) do
          {:ok, _run} ->
            :ok

          {:more, _run} ->
            {:snooze, 1}

          {:error, :unavailable} ->
            {:cancel, :source_type_unavailable}

          {:error, reason, _run} when reason in [:paused, :cancelled, :source_disabled] ->
            {:cancel, reason}

          {:error, {:rate_limited, seconds}, _run} ->
            {:snooze, seconds}

          {:error, reason, _run} when is_atom(reason) ->
            {:error, reason}

          {:error, _, _run} ->
            {:error, :collection_failed}
        end

      _missing_or_disabled ->
        {:cancel, :source_unavailable}
    end
  end

  # A bulk import may outlive Lifeline's 30 minute orphan threshold.
  # Renew only this executing attempt while the linked importer is alive.
  defp collect(%{kind: "wikipedia"} = source, %{id: id, attempt: attempt}) when is_integer(id) do
    task = Task.async(fn -> Collection.run(source) end)
    await_bulk(task, id, attempt)
  end

  defp collect(source, _job), do: Collection.run(source)

  defp await_bulk(task, id, attempt) do
    case Task.yield(task, :timer.minutes(5)) do
      {:ok, result} ->
        result

      {:exit, _} ->
        {:error, :import_interrupted, nil}

      nil ->
        result =
          Singularity.Repo.query!(
            """
            UPDATE styx_jobs SET attempted_at = timezone('utc', now())
            WHERE id = $1 AND attempt = $2 AND state = 'executing'
            """,
            [id, attempt]
          )

        if result.num_rows == 1 do
          await_bulk(task, id, attempt)
        else
          Task.shutdown(task, :brutal_kill)
          {:error, :unavailable}
        end
    end
  end
end
