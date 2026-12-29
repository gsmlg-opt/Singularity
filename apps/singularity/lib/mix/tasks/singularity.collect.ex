defmodule Mix.Tasks.Singularity.Collect do
  @shortdoc "Starts a source immediately and queues any remaining pages"
  @moduledoc "Usage: mix singularity.collect SOURCE_ID"

  use Mix.Task

  @requirements ["app.start"]

  @impl Mix.Task
  def run([id]) do
    source = Singularity.Sources.get_source!(String.to_integer(id))

    case Singularity.Collection.run(source) do
      {:ok, run} ->
        Mix.shell().info("ok: #{run.item_count} items, #{run.skipped_count} skipped")

      {:more, run} ->
        case Singularity.Collection.enqueue(source.id) do
          {:ok, _} ->
            Mix.shell().info(
              "saved page #{run.page_count}, queued continuation for run #{run.id}"
            )

          {:error, _} ->
            Mix.raise("page saved but could not queue continuation for run #{run.id}")
        end

      {:error, _reason, run} ->
        Mix.raise("failed: #{run.error}")

      {:error, :unavailable} ->
        Mix.raise("source #{source.id} is paused or unavailable")
    end
  end

  def run(_args), do: Mix.raise("usage: mix singularity.collect SOURCE_ID")
end
