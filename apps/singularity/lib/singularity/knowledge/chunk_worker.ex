defmodule Singularity.Knowledge.ChunkWorker do
  @moduledoc "Build local passage indexes even on installations with no model provider."
  use Styx.Worker,
    queue: :default,
    unique: [states: :incomplete, period: :infinity],
    max_attempts: 3

  @impl true
  def perform(_) do
    case Singularity.Knowledge.Chunks.refresh(24) do
      :more -> {:snooze, 1}
      :done -> :ok
    end
  end
end
