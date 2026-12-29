defmodule Singularity.Knowledge.LibraryWorker do
  @moduledoc "Extract local files or fetch a single remote article in its rate-limited queue."

  use Styx.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [keys: [:item_id], states: :incomplete, period: :infinity]

  @impl true
  def perform(%Styx.Job{args: %{"item_id" => id}} = job) do
    Singularity.Knowledge.Library.extract(id, job.attempt >= job.max_attempts)
  end
end
