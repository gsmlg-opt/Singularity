defmodule Singularity.System.Events do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Query
  alias Singularity.Repo

  schema "operation_events" do
    field :operation, :string
    field :success, :boolean
    field :rows, :integer
    field :files, :integer
    timestamps(type: :utc_datetime, updated_at: false)
  end

  def record!(operation, result) do
    entry = %__MODULE__{operation: operation, success: false}

    case result do
      {:ok, counts} ->
        Repo.insert!(%{entry | success: true, rows: counts.rows, files: counts.files})

      {:error, _} ->
        Repo.insert!(entry)
    end

    result
  end

  def recent do
    Repo.all(from event in __MODULE__, order_by: [desc: event.id], limit: 20)
  end
end
