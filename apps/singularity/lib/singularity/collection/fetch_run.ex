defmodule Singularity.Collection.FetchRun do
  use Ecto.Schema

  @type t :: %__MODULE__{}

  schema "fetch_runs" do
    belongs_to :source, Singularity.Sources.Source
    field :status, :string
    field :item_count, :integer, default: 0
    field :skipped_count, :integer, default: 0
    field :added_count, :integer, default: 0
    field :updated_count, :integer, default: 0
    field :removed_count, :integer, default: 0
    field :mode, :string, default: "sync"
    field :pending, :boolean, default: false
    field :scope, :string
    field :cursor, :map, redact: true
    field :replay_from, :integer
    field :replayable, :boolean, default: false
    field :page_count, :integer, default: 0
    field :byte_count, :integer, default: 0
    field :duplicate_count, :integer, default: 0
    field :unchanged_count, :integer, default: 0
    field :error, :string
    field :started_at, :utc_datetime
    field :finished_at, :utc_datetime
  end
end
