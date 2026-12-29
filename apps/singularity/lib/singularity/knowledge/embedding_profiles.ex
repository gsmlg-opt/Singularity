defmodule Singularity.Knowledge.EmbeddingProfiles do
  @moduledoc """
  Local choices between operator-approved embedding providers.
  Only a provider alias, an opaque identity and model parameters are saved.
  """
  alias Singularity.{Repo, Settings}
  alias Singularity.Knowledge.{Embeddings, EmbeddingWorker}

  @key "embedding_profiles_v1"
  @limit 32
  @probe "Singularity embedding connection test"

  # A v0.8 operator's permission to send short excerpts does not authorize
  # sending the entire library. A separate deployment flag is required.
  defp passages?, do: Application.get_env(:singularity, :embedding_passages) == true

  @doc false
  def current do
    with true <- passages?(),
         providers when map_size(providers) > 0 <- providers() do
      state = load()
      resolve(providers, state, state["active"])
    else
      _ -> :disabled
    end
  end

  def embedding_status do
    providers = providers()
    state = load()
    active = state["active"]
    enabled = passages?()

    rows =
      for profile <- profiles(state) do
        id = profile["id"]
        available = match?({:ok, _}, resolve(providers, state, id))

        %{
          id: id,
          provider: profile["provider"],
          model: profile["model"],
          dimensions: profile["dimensions"],
          available: available,
          selected: id == active and available,
          active: enabled and id == active and available,
          managed: id != "environment"
        }
      end

    counts =
      case resolve(providers, state, active) do
        {:ok, opts} when enabled -> Embeddings.progress(opts)
        _ -> nil
      end

    %{
      passages: enabled,
      selected: Enum.find(rows, & &1.selected),
      providers: providers |> Map.keys() |> Enum.sort(),
      profiles: rows,
      active: Enum.find(rows, & &1.active),
      counts: counts
    }
  end

  def save_embedding_profile(%{"provider" => alias_name, "model" => model, "dimensions" => width})
      when is_binary(alias_name) and is_binary(model) and byte_size(model) <= 256 do
    providers = providers()

    with opts when is_list(opts) <- providers[alias_name],
         model = String.trim(model),
         true <- valid_model?(model),
         dimensions when dimensions in 1..8192 <- dimensions(width) do
      id = identity(opts, model, dimensions)

      profile = %{
        "provider" => alias_name,
        "id" => id,
        "model" => model,
        "dimensions" => dimensions
      }

      change(fn state ->
        cond do
          Enum.any?(state["profiles"], &(&1["id"] == id)) ->
            {:error, :duplicate}

          length(state["profiles"]) >= @limit ->
            {:error, :limit}

          true ->
            save(%{state | "profiles" => state["profiles"] ++ [profile]})
            {:ok, id}
        end
      end)
    else
      _ -> {:error, :invalid_profile}
    end
  end

  def save_embedding_profile(_), do: {:error, :invalid_profile}

  def remove_embedding_profile(id) do
    change(fn state ->
      {remove, keep} = Enum.split_with(state["profiles"], &(&1["id"] == id))

      cond do
        remove == [] ->
          {:error, :unknown_profile}

        state["active"] == id and match?({:ok, _}, resolve(providers(), state, id)) ->
          {:error, :active_profile}

        true ->
          selected = if state["active"] == id, do: "off", else: state["active"]
          save(%{state | "profiles" => keep, "active" => selected})
          {:ok, :removed}
      end
    end)
  end

  def activate_embedding_profile(id) do
    change(fn state ->
      cond do
        id == "off" ->
          save(%{state | "active" => "off"})
          {:ok, :paused}

        not passages?() ->
          {:error, :passages_disabled}

        match?({:ok, _}, resolve(providers(), state, id)) ->
          save(%{state | "active" => id})
          schedule()

        true ->
          {:error, :unavailable}
      end
    end)
  end

  def reindex_embeddings(id) do
    change(fn state ->
      with true <- passages?(),
           ^id <- state["active"],
           {:ok, config} <- resolve(providers(), state, id) do
        Embeddings.clear_index!(config)
        schedule()
      else
        false -> {:error, :passages_disabled}
        _ -> {:error, :unavailable}
      end
    end)
  end

  def test_embedding_profile(id) do
    with {:ok, config} <- resolve(providers(), load(), id),
         {:ok, [_]} <- Embeddings.request(config, [@probe], 5_000) do
      :ok
    else
      :disabled -> {:error, :unavailable}
      {:error, _} = error -> error
    end
  end

  # Serialize changes even on the first insert, before a settings row exists.
  defp change(fun) do
    Repo.transact(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [@key])
      fun.(load())
    end)
  end

  defp schedule do
    case Styx.insert(EmbeddingWorker.new(%{})) do
      {:ok, _job} -> {:ok, :scheduled}
      {:error, _} -> {:error, :queue}
    end
  end

  defp load do
    case Settings.get(@key) do
      nil -> %{"active" => "environment", "profiles" => []}
      raw -> JSON.decode!(raw)
    end
  end

  defp save(state) do
    {:ok, _} = Settings.put(@key, JSON.encode!(state))
  end

  defp dimensions(n) when is_integer(n), do: n

  defp dimensions(s) when is_binary(s) and byte_size(s) in 1..4 do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp dimensions(_), do: nil

  defp valid_model?(name),
    do:
      is_binary(name) and byte_size(name) in 1..256 and
        String.valid?(name) and not Regex.match?(~r/[\x00-\x1f\x7f]/, name)

  defp profiles(state) do
    opts = Application.get_env(:singularity, Embeddings, [])

    if valid_model?(opts[:model]) and opts[:dimensions] in 1..8192 and valid_url?(opts[:url]) do
      [
        %{
          "id" => "environment",
          "provider" => "default",
          "model" => opts[:model],
          "dimensions" => opts[:dimensions]
        }
        | state["profiles"]
      ]
    else
      state["profiles"]
    end
  end

  defp providers do
    opts = Application.get_env(:singularity, Embeddings, [])
    defaults = if valid_url?(opts[:url]), do: %{"default" => opts}, else: %{}
    trusted = Application.get_env(:singularity, __MODULE__, [])
    entries = trusted[:providers]

    if is_map(entries) do
      for {name, url} <- entries,
          is_binary(name) and name != "default" and
            Regex.match?(~r/\A[a-z][a-z0-9_]{0,62}\z/, name),
          valid_url?(url),
          into: defaults do
        {name, [url: url, adapter: trusted[:adapter]]}
      end
    else
      defaults
    end
  end

  defp valid_url?(url) when is_binary(url) do
    case URI.new(url) do
      {:ok,
       %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil, port: port}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" and port in 1..65535 ->
        true

      _ ->
        false
    end
  end

  defp valid_url?(_), do: false

  # A saved profile must never send data to an operator alias repointed to a
  # different endpoint. A key rotation alone should not invalidate cached data.
  defp identity(opts, model, dimensions) do
    :crypto.hash(:sha256, [opts[:url], 0, model, 0, Integer.to_string(dimensions)])
    |> Base.url_encode64(padding: false)
  end

  defp resolve(providers, state, id) do
    with %{"provider" => name, "model" => model, "dimensions" => width} <-
           Enum.find(profiles(state), &(&1["id"] == id)),
         opts when is_list(opts) <- providers[name],
         true <- id == "environment" or id == identity(opts, model, width) do
      key =
        if name == "default",
          do: opts[:api_key],
          else: System.get_env("EMBEDDING_#{String.upcase(name)}_API_KEY")

      {:ok, Keyword.merge(opts, model: model, dimensions: width, api_key: key)}
    else
      _ -> :disabled
    end
  end
end
