defmodule Singularity.Collector do
  @moduledoc """
  The only extension point for new source types.

  A collector fetches and parses; it never touches the database. Register
  implementations under `config :singularity, :collectors`.
  """

  alias Singularity.Collector.Result

  @type field :: %{
          name: atom(),
          type: :string | :select | :integer | :autocomplete,
          label: String.t(),
          required: boolean(),
          options: [String.t() | {label :: String.t(), value :: String.t()}]
        }

  @callback kind() :: String.t()
  @callback label() :: String.t()
  @callback config_fields() :: [field()]
  @callback default_interval_minutes() :: pos_integer()
  @callback validate_config(map()) :: {:ok, map()} | {:error, [{atom(), String.t()}]}
  @callback fetch(config :: map(), now :: DateTime.t()) :: {:ok, Result.t()} | {:error, term()}

  @doc """
  The Styx queue its collection jobs run in, so requests to one site share
  that queue's rate limit. Defaults to `:collect`.
  """
  @callback queue() :: atom()

  @callback fetch_page(map(), DateTime.t(), map(), map()) ::
              {:ok, Singularity.Collector.Page.t()} | :not_modified | {:error, term()}
  @callback parse_page(map(), DateTime.t(), map(), binary()) ::
              {:ok, Result.t(), map() | nil} | {:error, term()}
  @doc "Bulk inventories use a dedicated importer while sharing the source lifecycle."
  @callback bulk() :: module()
  @callback next_run_at(DateTime.t()) :: DateTime.t()
  @optional_callbacks bulk: 0, next_run_at: 1, queue: 0, fetch: 2, fetch_page: 4, parse_page: 4

  def paged?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :fetch_page, 4) and
      function_exported?(module, :parse_page, 4)
  end

  @spec all() :: [module()]
  def all, do: Application.get_env(:singularity, :collectors, [])

  @doc "The queue for a collector module (`:collect` unless it defines `queue/0`)."
  @spec queue(module()) :: atom()
  def queue(collector) do
    if Code.ensure_loaded?(collector) and function_exported?(collector, :queue, 0),
      do: collector.queue(),
      else: :collect
  end

  @spec fetch_module(String.t()) :: {:ok, module()} | :error
  def fetch_module(kind) when is_binary(kind) do
    case Enum.find(all(), &(&1.kind() == kind)) do
      nil -> :error
      module -> {:ok, module}
    end
  end
end
