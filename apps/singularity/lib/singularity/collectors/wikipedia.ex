defmodule Singularity.Collectors.Wikipedia do
  @moduledoc "Fixed monthly Wikimedia Enterprise Structured Contents subscription."
  @behaviour Singularity.Collector
  @impl true
  def kind, do: "wikipedia"
  @impl true
  def label, do: "English Wikipedia"
  @impl true
  def queue, do: :wikimedia
  @impl true
  def config_fields, do: []
  @impl true
  def validate_config(config) when config == %{}, do: {:ok, %{}}
  def validate_config(_), do: {:error, [config: "is fixed to enwiki_namespace_0"]}
  @impl true
  def default_interval_minutes, do: 43_200
  @impl true
  def bulk(), do: Singularity.Wikipedia.Sync

  # The second day at 02:00 Asia/Shanghai is the first at 18:00 UTC.
  @impl true
  def next_run_at(now) do
    first = now |> DateTime.to_date() |> Date.beginning_of_month()
    slot = DateTime.new!(first, ~T[18:00:00])

    if DateTime.before?(now, slot),
      do: slot,
      else: DateTime.new!(Date.add(Date.end_of_month(first), 1), ~T[18:00:00])
  end
end
