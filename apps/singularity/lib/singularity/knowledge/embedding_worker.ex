defmodule Singularity.Knowledge.EmbeddingWorker do
  @moduledoc "Backfills missing vectors, one bounded embedding request per job execution."

  use Styx.Worker,
    queue: :embeddings,
    unique: [states: :incomplete, period: :infinity],
    max_attempts: 1

  alias Singularity.Knowledge.Embeddings

  @impl true
  def perform(_job) do
    case Embeddings.backfill() do
      {:ok, :more} -> {:snooze, 1}
      {:ok, :done} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
