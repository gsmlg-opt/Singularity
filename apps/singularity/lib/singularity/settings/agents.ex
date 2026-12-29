defmodule Singularity.Settings.Agents do
  @moduledoc "Opt-in managed bearer credentials and a bounded record of admission decisions."

  import Ecto.Query
  alias Singularity.Repo

  defmodule Token do
    @moduledoc false
    use Ecto.Schema

    schema "agent_tokens" do
      field :name, :string
      field :digest, :binary, redact: true
      field :generation, :integer, default: 1
      timestamps(type: :utc_datetime)
    end
  end

  defmodule Event do
    @moduledoc false
    use Ecto.Schema

    schema "agent_access_events" do
      field :operation, :string
      field :decision, :string
      field :token_id, :integer
      field :generation, :integer
      timestamps(type: :utc_datetime, updated_at: false)
    end
  end

  def enabled?, do: Application.get_env(:singularity, :agent_management, false) == true

  def overview do
    tokens =
      from t in Token,
        order_by: [desc: t.id],
        select: map(t, [:id, :name, :generation, :updated_at])

    events =
      from e in Event,
        order_by: [desc: e.id],
        limit: 50,
        select: map(e, [:operation, :decision, :token_id, :generation, :inserted_at])

    %{enabled?: enabled?(), tokens: Repo.all(tokens), events: Repo.all(events)}
  end

  def issue(name) do
    with true <- enabled?(),
         {:ok, name} <- normalize(name) do
      {secret, digest} = generate()

      Repo.transact(fn ->
        case Repo.insert(%Token{name: name, digest: digest},
               on_conflict: :nothing,
               conflict_target: :name,
               log: false
             ) do
          {:ok, %{id: nil}} ->
            {:error, :duplicate_name}

          {:ok, token} ->
            record(:management, :issued, token.id, token.generation)
            {:ok, secret}
        end
      end)
    else
      false -> {:error, :disabled}
      error -> error
    end
  end

  def rotate(id, generation) do
    update_token(id, generation, fn target ->
      {secret, digest} = generate()
      now = DateTime.truncate(DateTime.utc_now(), :second)
      changes = [inc: [generation: 1], set: [digest: digest, updated_at: now]]

      case Repo.update_all(target, changes, log: false) do
        {0, _} ->
          {:error, :stale}

        {1, _} ->
          record(:management, :rotated, id, generation + 1)
          {:ok, secret}
      end
    end)
  end

  def revoke(id, generation) do
    update_token(id, generation, fn target ->
      case Repo.delete_all(target) do
        {0, _} ->
          {:error, :stale}

        {1, _} ->
          record(:management, :revoked, id, generation)
          {:ok, :revoked}
      end
    end)
  end

  defp update_token(id, generation, fun) do
    cond do
      not enabled?() ->
        {:error, :disabled}

      id not in 1..9_223_372_036_854_775_807 or generation not in 1..2_147_483_647 ->
        {:error, :stale}

      true ->
        target = from t in Token, where: t.id == ^id and t.generation == ^generation
        Repo.transact(fn -> fun.(target) end)
    end
  end

  defp normalize(name) when is_binary(name) and byte_size(name) <= 256 do
    name = String.trim(name)

    if name != "" and String.valid?(name) and not Regex.match?(~r/\p{C}/u, name) and
         length(String.to_charlist(name)) <= 64,
       do: {:ok, name},
       else: {:error, :invalid_name}
  end

  defp normalize(_), do: {:error, :invalid_name}

  defp generate do
    secret = "sgt_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    {secret, :crypto.hash(:sha256, secret)}
  end

  # Accept only the generated wire format. The deployment bearer is verified separately.
  defp lookup("sgt_" <> suffix = secret) when byte_size(suffix) == 43 do
    if enabled?() do
      digest = :crypto.hash(:sha256, secret)

      Repo.one(from(t in Token, where: t.digest == ^digest, select: {t.id, t.generation}),
        log: false
      )
    end
  end

  defp lookup(_), do: nil

  def authorize(operation, claim) when operation in [:mcp, :read, :search] do
    case claim do
      :environment ->
        record(operation, :environment)

      :origin ->
        record(operation, :origin)

      presented ->
        case lookup(presented) do
          {id, generation} -> record(operation, :managed, id, generation)
          nil -> record(operation, :unauthorized)
        end
    end
  end

  # PostgreSQL allocates the sequence across replicas. A late concurrent writer must
  # not replace a newer event sharing the same slot after the counter wraps.
  defp record(operation, decision, id \\ nil, generation \\ nil) do
    Repo.query!(
      """
      INSERT INTO agent_access_events (operation, decision, token_id, generation, inserted_at)
      VALUES ($1, $2, $3, $4, timezone('utc', now()))
      ON CONFLICT (slot) DO UPDATE
      SET (id, operation, decision, token_id, generation, inserted_at) =
          (EXCLUDED.id, EXCLUDED.operation, EXCLUDED.decision,
           EXCLUDED.token_id, EXCLUDED.generation, EXCLUDED.inserted_at)
      WHERE agent_access_events.id < EXCLUDED.id
      """,
      [Atom.to_string(operation), Atom.to_string(decision), id, generation],
      log: false
    )

    decision
  end
end
