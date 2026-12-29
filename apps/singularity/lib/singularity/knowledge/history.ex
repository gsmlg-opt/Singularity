defmodule Singularity.Knowledge.History do
  @moduledoc "Curated links and reversible versions of the text exposed to a reader."
  import Ecto.Query
  alias Singularity.{Knowledge, Repo}
  alias Singularity.Knowledge.Item

  defmodule Link do
    @moduledoc false
    use Ecto.Schema

    schema "item_links" do
      field :from_id, :integer
      field :to_id, :integer
      timestamps(type: :utc_datetime, updated_at: false)
    end
  end

  defmodule Version do
    @moduledoc false
    use Ecto.Schema

    schema "item_versions" do
      field :item_id, :integer
      field :revision, :integer
      field :title, :string
      field :summary, :string
      field :content, :string
      field :readme, :string
      field :instruction, :string
      field :author, :string
      field :isbn, :string
      field :source_locations, :map
      timestamps(type: :utc_datetime, updated_at: false)
    end
  end

  @fields [:title, :content, :summary, :readme, :instruction]
  @max 9_223_372_036_854_775_807

  def overview!(id, page) when page in 1..1_000_000 do
    item =
      from(i in Item, select: struct(i, [:id, :title, :external_id, :kind, :revision]))
      |> Repo.get!(id)

    links =
      from(l in Link,
        join: i in Item,
        on:
          i.id ==
            fragment("CASE WHEN ? = ? THEN ? ELSE ? END", l.from_id, ^item.id, l.to_id, l.from_id),
        where: l.from_id == ^item.id or l.to_id == ^item.id,
        order_by: [desc: l.id],
        select: %{
          id: l.id,
          outgoing: l.from_id == ^item.id,
          item: struct(i, [:id, :title, :kind, :external_id])
        }
      )
      |> Repo.all()

    versions =
      from(v in Version,
        where: v.item_id == ^item.id,
        order_by: [desc: v.revision],
        limit: 21,
        offset: ^((page - 1) * 20),
        select: struct(v, [:revision, :inserted_at, :title])
      )
      |> Repo.all()

    {rows, extra} = Enum.split(versions, 20)
    %{item: item, links: links, versions: rows, more: extra != []}
  end

  def link(from_id, to_id) when from_id in 1..@max and to_id in 1..@max and from_id != to_id do
    Repo.transact(fn ->
      ids =
        Repo.all(
          from i in Item,
            where: i.id in ^[from_id, to_id],
            order_by: i.id,
            select: i.id,
            lock: "FOR UPDATE"
        )

      if length(ids) == 2 do
        Knowledge.retain_items!(ids)

        Repo.insert(%Link{from_id: from_id, to_id: to_id},
          on_conflict: :nothing,
          conflict_target: [:from_id, :to_id]
        )
      else
        {:error, :not_found}
      end
    end)
  end

  def link(_, _), do: {:error, :invalid_link}

  def unlink(item_id, link_id) when link_id in 1..@max do
    case Repo.delete_all(
           from l in Link,
             where: l.id == ^link_id and (l.from_id == ^item_id or l.to_id == ^item_id)
         ) do
      {1, _} -> :ok
      _ -> {:error, :not_found}
    end
  end

  def unlink(_, _), do: {:error, :not_found}

  def version(id, revision) when revision in 1..@max,
    do: Repo.get_by(Version, item_id: id, revision: revision)

  def version(_, _), do: nil

  def snapshot(%Item{} = item, nil), do: item
  def snapshot(%Item{revision: revision} = item, revision), do: item

  def snapshot(item, revision) do
    case version(item.id, revision) do
      nil -> nil
      v -> struct(item, Map.put(values(item, v), :revision, revision))
    end
  end

  def restore(id, revision, expected) do
    Repo.transact(fn ->
      with %Item{} = current <- Item |> lock("FOR UPDATE") |> Repo.get(id),
           true <- expected == current.revision,
           %Version{} = v <- version(id, revision) do
        changes = values(current, v)

        if Enum.all?(changes, fn {key, value} -> Map.fetch!(current, key) == value end) do
          {:error, :unchanged}
        else
          now = DateTime.utc_now() |> DateTime.truncate(:second)

          changes =
            if v.content != current.content,
              do: Map.put(changes, :content_updated_at, now),
              else: changes

          Knowledge.retain_items!([id])

          current
          |> Ecto.Changeset.change(Map.put(changes, :removal_due_at, nil))
          |> Repo.update()
        end
      else
        false -> {:error, :stale}
        nil -> {:error, :not_found}
      end
    end)
  end

  defp values(item, version) do
    attrs =
      item.attributes
      |> Map.drop(["author", "isbn"])
      |> Map.merge(
        Map.reject(%{"author" => version.author, "isbn" => version.isbn}, fn {_, v} ->
          is_nil(v)
        end)
      )

    # A restore cannot reuse page offsets for a different document revision.
    attrs =
      if version.content == item.content do
        attrs
      else
        attrs |> Map.delete("content_locations") |> Map.merge(version.source_locations || %{})
      end

    Map.take(version, @fields) |> Map.put(:attributes, attrs)
  end
end
