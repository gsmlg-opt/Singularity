defmodule Singularity.System.Jobs do
  @moduledoc false
  import Ecto.Query
  alias Singularity.{Knowledge, Repo}
  alias Styx.Job

  # Only workers that implement uniqueness and take a single known key.
  @workers Map.new(
             [
               Singularity.Collection.CollectSourceWorker,
               Knowledge.BookImportWorker,
               Knowledge.BookMetadataWorker,
               Knowledge.LibraryWorker,
               Knowledge.FetchDetailsWorker,
               Knowledge.FetchReadmeWorker,
               Knowledge.EmbeddingWorker
             ],
             &{Styx.Worker.to_string(&1), &1}
           )

  def failed do
    from(j in eligible(),
      order_by: [desc: j.attempted_at, desc: j.id],
      limit: 25,
      select: map(j, [:id, :queue, :worker, :attempt, :max_attempts, :state, :attempted_at])
    )
    |> Repo.all()
  end

  def retry(id) when is_integer(id) and id in 1..9_223_372_036_854_775_807 do
    Repo.transact(fn ->
      case eligible() |> lock("FOR UPDATE SKIP LOCKED") |> Repo.get(id, log: false) do
        nil ->
          {:error, :unavailable}

        %{state: "retryable"} ->
          :ok = Styx.retry_job(id)
          {:ok, id}

        job ->
          requeue(job)
      end
    end)
  end

  def retry(s) when is_binary(s) and byte_size(s) <= 19 do
    case Integer.parse(s) do
      {id, ""} -> retry(id)
      _ -> {:error, :unavailable}
    end
  end

  def retry(_), do: {:error, :unavailable}

  defp eligible do
    from j in Job,
      where:
        j.worker in ^Map.keys(@workers) and j.state in ["retryable", "discarded"] and
          is_nil(fragment("?->>'requeued_as'", j.meta))
  end

  defp requeue(job) do
    # Retrying a discarded job in place would bypass the unique insert path.
    worker = Map.fetch!(@workers, job.worker)

    case Styx.insert(worker.new(job.args, queue: job.queue)) do
      {:ok, %{conflict?: false, id: id}} when is_integer(id) ->
        Repo.update_all(
          from(j in Job, where: j.id == ^job.id),
          [set: [meta: Map.put(job.meta, "requeued_as", id)]],
          log: false
        )

        {:ok, id}

      {:ok, _} ->
        {:error, :already_active}

      {:error, _} ->
        {:error, :unavailable}
    end
  end
end
