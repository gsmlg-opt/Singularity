defmodule Singularity.Wikipedia.Transfer do
  @moduledoc false
  import Ecto.Query
  alias Singularity.{Collection, DataDir, Download, Repo}
  alias Singularity.Sources.Source
  alias Singularity.Wikipedia.{Client, Store}

  @states [:downloading, :queued, :paused, :cancelling, :cancelled, :failed, :complete]
  @default %{
    bytes: 0,
    total: 0,
    completed_parts: 0,
    total_parts: 0,
    bytes_per_second: 0,
    eta_seconds: nil
  }

  def subscribe(id), do: Phoenix.PubSub.subscribe(Singularity.PubSub, topic(id))
  defp topic(id), do: "download:#{id}"
  defp notify(id), do: Phoenix.PubSub.broadcast(Singularity.PubSub, topic(id), {:download, id})

  def status(id) do
    with %{"state" => name} = data <- Repo.one(from s in query(id), select: s.download),
         state when not is_nil(state) <- Enum.find(@states, &(Atom.to_string(&1) == name)) do
      Enum.reduce(@default, %{state: state}, fn {key, default}, acc ->
        Map.put(acc, key, Map.get(data, Atom.to_string(key), default))
      end)
    else
      _ -> nil
    end
  end

  defp query(id), do: from(s in Source, where: s.kind == "wikipedia" and s.id == ^id)
  defp locked(id), do: Repo.one(from s in query(id), lock: "FOR UPDATE")

  def control(id, action) do
    result =
      Repo.transact(fn ->
        case {locked(id), action} do
          {%{download: %{"state" => "downloading"}} = source, :pause} ->
            change(source, "paused")

          {%{enabled: true, download: %{"state" => "paused"}} = source, :resume} ->
            with {:ok, _} <- change(source, "queued"),
                 {:ok, job} <- Collection.enqueue(id) do
              # The pausing job can still own the unique slot for a moment.
              if job.conflict?,
                do: reschedule(id, DateTime.utc_now() |> DateTime.add(60, :second))

              {:ok, :queued}
            end

          {%{download: %{"state" => state}} = source, :cancel}
          when state in ["downloading", "failed", "paused"] ->
            reschedule(id, Singularity.Collectors.Wikipedia.next_run_at(DateTime.utc_now()))
            change(source, "cancelling")

          _ ->
            {:error, :unavailable}
        end
      end)

    with {:ok, _} <- result do
      notify(id)

      if action == :cancel do
        # If busy the writer performs cleanup as it exits, under the same lock.
        case Store.exclusive(fn -> finish_cancel(id) end) do
          {:error, :busy} -> :ok
          other -> other
        end
      else
        :ok
      end
    end
  end

  defp reschedule(id, date) do
    Repo.update_all(query(id), set: [next_run_at: DateTime.truncate(date, :second)])
  end

  defp change(source, state) do
    data = Map.put(source.download || %{}, "state", state)
    Repo.update_all(query(source.id), set: [download: data])
    {:ok, state}
  end

  # A crash between persisting the cancellation and deleting its partial
  # file must not leave a subscription permanently unschedulable.
  def recover_cancel do
    case Repo.one(
           from s in Source,
             where: s.kind == "wikipedia" and s.download["state"] == "cancelling",
             select: s.id
         ) do
      nil -> :ok
      id -> Store.exclusive(fn -> finish_cancel(id) end)
    end
  end

  def unchanged(id) do
    {updated, _} =
      Repo.update_all(
        from(s in query(id),
          where: fragment("?->>'state'", s.download) in ["queued", "downloading", "failed"]
        ),
        set: [download: nil]
      )

    if updated > 0, do: notify(id)
    :ok
  end

  # Only called while holding the snapshot writer lock. Never trust a path
  # from the database, nor remove an already published file.
  def finish_cancel(id) do
    case Repo.get(Source, id) do
      %{kind: "wikipedia", download: %{"state" => "cancelling"} = data} = source ->
        with :ok <- discard(data) do
          change(%{source | download: %{}}, "cancelled")
          notify(id)
        else
          _ ->
            change(source, "failed")
            notify(id)
            {:error, :snapshot_storage}
        end

      _ ->
        :ok
    end
  end

  defp discard(%{"file" => file}) when is_binary(file) do
    if Regex.match?(~r/\A[0-9a-f]{64}\.tar\.gz\z/, file),
      do: Download.discard(Path.join(DataDir.path!("wikipedia"), file)),
      else: {:error, :invalid_file}
  end

  defp discard(_), do: :ok

  # The subscription is a singleton and the snapshot writer lock is held.
  # Reclaim obsolete partials before the next edition checks free space.
  defp retire_partials(current) do
    dir = Path.dirname(current)

    for name <- File.ls!(dir),
        [_, file] <- [Regex.run(~r/\A([0-9a-f]{64}\.tar\.gz)\.part(?:\.meta(?:\.tmp)?)?\z/, name)],
        Path.join(dir, file) != current do
      File.rm!(Path.join(dir, name))
    end

    :ok
  end

  def fetch(id, info, path, token) do
    retire_partials(path)
    file = Path.basename(path)
    progress = fn stats -> update(id, file, stats, "downloading") end
    opts = Keyword.put(Application.get_env(:singularity, Download, []), :progress, progress)

    with :ok <- Client.download(info, path, token, opts) do
      size = File.stat!(path).size
      count = div(size - 1, Keyword.get(opts, :chunk_size, 128 * 1024 * 1024)) + 1

      update(
        id,
        file,
        %{@default | bytes: size, total: size, completed_parts: count, total_parts: count},
        "complete"
      )
    end
  end

  # Lock only for a single progress sample. User commands and progress cannot
  # overwrite one another between the state check and the update.
  defp update(id, file, stats, state) do
    result =
      Repo.transact(fn ->
        case locked(id) do
          %{download: %{"state" => "paused"}} ->
            {:error, :paused}

          %{download: %{"state" => action}} when action in ["cancelled", "cancelling"] ->
            {:error, :cancelled}

          %{enabled: true} ->
            data = Map.merge(stats, %{state: state, file: file})
            Repo.update_all(query(id), set: [download: data])
            {:ok, :saved}

          _ ->
            {:error, :source_disabled}
        end
      end)

    with {:ok, :saved} <- result, do: notify(id)
  end

  def failed(id, reason) do
    {:ok, outcome} =
      Repo.transact(fn ->
        case locked(id) do
          %{download: %{"state" => "paused"}} ->
            {:ok, :paused}

          %{download: %{"state" => state}} when state in ["cancelling", "cancelled"] ->
            {:ok, :cancelled}

          %{download: %{"state" => "queued"}} when reason == :paused ->
            {:ok, :paused}

          %{download: %{"state" => state}} = source when state in ["downloading", "queued"] ->
            change(source, "failed")
            {:ok, reason}

          _ ->
            {:ok, reason}
        end
      end)

    notify(id)
    outcome
  end
end
