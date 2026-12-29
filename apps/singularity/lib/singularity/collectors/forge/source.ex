defmodule Singularity.Collectors.Forge.Source do
  @moduledoc false

  defmacro __using__(options) do
    quote bind_quoted: [options: options] do
      @behaviour Singularity.Collector
      alias Singularity.Collectors.Forge

      @provider Keyword.fetch!(options, :provider)
      @field Keyword.fetch!(options, :field)
      @label Keyword.fetch!(options, :label)
      @kind Keyword.fetch!(options, :kind)

      @impl true
      def kind, do: @kind

      @impl true
      def label, do: @label

      @impl true
      def queue, do: Forge.queue(@provider)

      @impl true
      def default_interval_minutes, do: 1440

      @impl true
      def config_fields, do: Forge.fields(@provider, @field)

      @impl true
      def validate_config(config), do: Forge.validate(@provider, @field, config)

      @impl true
      def fetch_page(config, now, cursor, validators) do
        Forge.fetch(@provider, @field, config, now, cursor, validators)
      end

      @impl true
      def parse_page(config, now, cursor, body) do
        Forge.parse(@provider, @field, config, now, cursor, body)
      end
    end
  end
end
