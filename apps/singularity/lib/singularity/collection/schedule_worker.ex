defmodule Singularity.Collection.ScheduleWorker do
  @moduledoc "Runs every minute; enqueues a collection for each due source."

  use Styx.Worker, queue: :default, max_attempts: 3

  alias Singularity.Sources

  @impl Styx.Worker
  def perform(_job) do
    Singularity.Wikipedia.Transfer.recover_cancel()
    Sources.claim_due_sources(DateTime.utc_now())
    :ok
  end
end
