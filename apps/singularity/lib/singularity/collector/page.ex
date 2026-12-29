defmodule Singularity.Collector.Page do
  @moduledoc "A bounded response. Only cache validators may accompany the original bytes."
  @enforce_keys [:body]
  @derive {Inspect, except: [:body, :validators]}
  defstruct [:body, validators: %{}]
  @type t :: %__MODULE__{body: binary(), validators: map()}
end
