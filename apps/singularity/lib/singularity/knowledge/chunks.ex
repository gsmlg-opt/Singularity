defmodule Singularity.Knowledge.Chunks do
  @moduledoc "Revision-pinned passage index. Offsets use the same grapheme units as Reader."

  import Ecto.Query
  alias Singularity.Knowledge.Item
  alias Singularity.Repo

  @width 900
  @overlap 80
  @break ~r/\r?\n(?:[ \t]*\r?\n)+/u

  def refresh(limit) when is_integer(limit) and limit > 0 do
    ids =
      Repo.all(
        from i in Item,
          where:
            fragment("NOT EXISTS (SELECT 1 FROM knowledge_chunks c WHERE c.item_id = ?)", i.id),
          order_by: i.id,
          select: i.id,
          limit: ^(limit + 1)
      )

    {batch, rest} = Enum.split(ids, limit)
    Enum.each(batch, &index/1)
    if rest == [], do: :done, else: :more
  end

  # Serialize only one item at a time. Recheck after the row lock because a
  # concurrent embedding job may have prepared this revision in the meantime.
  defp index(id) do
    {:ok, _} =
      Repo.transact(
        fn ->
          with %Item{} = item <-
                 Repo.one(from i in Item, where: i.id == ^id, lock: "FOR UPDATE SKIP LOCKED"),
               false <- Repo.exists?(from c in "knowledge_chunks", where: c.item_id == ^id) do
            item
            |> passages()
            |> Stream.chunk_every(128)
            |> Enum.each(&Repo.insert_all("knowledge_chunks", &1, log: false))
          end

          {:ok, :indexed}
        end,
        timeout: 120_000
      )
  end

  def passages(item) do
    sections =
      Enum.reject([:content, :readme, :instruction, :summary], &(Map.get(item, &1) in [nil, ""]))

    fields = if sections == [], do: [:title], else: sections

    fields
    |> Stream.flat_map(fn field ->
      text = Map.fetch!(item, field)

      base = %{
        item_id: item.id,
        revision: item.revision,
        section: Atom.to_string(field),
        sha256: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
      }

      anchors = locations(item, field, text)

      Stream.unfold({text, 0, 1, anchors, %{}}, fn
        {"", _, _, _, _} ->
          nil

        {rest, start, paragraph, upcoming, previous} ->
          {current, next} = Enum.split_while(upcoming, &(&1.offset <= start))
          here = List.last(current, previous)
          boundary = if next == [], do: @width + 1, else: hd(next).offset - start
          {window, tail} = String.split_at(rest, min(@width, boundary))
          size = String.length(window)

          consumed =
            if tail == "" or size == boundary do
              window
            else
              advance_window(window, size - @overlap)
            end

          advance = String.length(consumed)

          after_window =
            binary_part(rest, byte_size(consumed), byte_size(rest) - byte_size(consumed))

          count = length(Regex.scan(@break, consumed))

          row =
            Map.merge(base, %{
              start_offset: start,
              size: size,
              paragraph: paragraph,
              chapter: here[:chapter],
              page: here[:page],
              body: window
            })

          {row, {after_window, start + advance, paragraph + count, next, here}}
      end)
    end)
    |> Stream.with_index(fn row, index -> Map.put(row, :ordinal, index) end)
  end

  # Avoid splitting a blank line between consecutive start positions. Both the
  # indexer and the excerpt selector count whole paragraph separators.
  defp advance_window(window, step) do
    {left, right} = String.split_at(window, step)

    case {Regex.run(~r/\r?\n[ \t]*\z/u, left), Regex.run(~r/\A[ \t]*\r?\n/u, right)} do
      {[_], [suffix]} -> left <> suffix
      _ -> left
    end
  end

  defp locations(item, field, text) do
    entries = if field == :content, do: item.attributes["content_locations"]

    markers =
      for %{"offset" => n} = m <- List.wrap(entries), is_integer(n) and n >= 0 do
        chapter = if is_binary(m["chapter"]), do: String.slice(m["chapter"], 0, 256)
        page = if is_integer(m["page"]) and m["page"] in 1..2_147_483_647, do: m["page"]
        %{offset: n, chapter: chapter, page: page}
      end

    if markers == [], do: headings(text), else: Enum.sort_by(markers, & &1.offset)
  end

  # Regex returns byte positions. Convert each intervening segment just once.
  defp headings(text) do
    Regex.scan(~r/^\#{1,6}[ \t]+([^\r\n]+)/mu, text, return: :index)
    |> Enum.map_reduce({0, 0}, fn [{pos, _}, {first, len}], {prev, offset} ->
      at = offset + String.length(binary_part(text, prev, pos - prev))
      label = binary_part(text, first, len) |> String.trim() |> String.slice(0, 256)
      {%{offset: at, chapter: label}, {pos, at}}
    end)
    |> elem(0)
  end
end
