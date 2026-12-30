defmodule Singularity.Wikipedia.Store do
  @moduledoc """
  Immutable English Wikipedia revisions and two published inventory pointers.
  COPY only the current batch into a temporary table. The checkpoint, new
  revisions and inventory entries commit together. An interrupted import
  reopens the same immutable bundle and skips already committed lines.
  """
  alias Singularity.Repo
  alias Singularity.Wikipedia.{Archive, Article}

  @lock 0x53494E4757494B49
  @batch_bytes 8 * 1024 * 1024
  @batch_rows 1000

  # Hold one session lock across the transfer and import, never a transaction
  # across network I/O. Process failure closes the connection and releases it.
  def exclusive(fun) do
    Repo.checkout(
      fn ->
        case rows("SELECT pg_try_advisory_lock($1)", [@lock]) do
          [[true]] ->
            try do
              fun.()
            after
              rows("SELECT pg_advisory_unlock($1)", [@lock])
            end

          _ ->
            {:error, :busy}
        end
      end,
      timeout: :infinity
    )
  end

  def generations do
    rows(
      "SELECT state, id, version, date_modified, article_count FROM wikipedia_snapshots WHERE state IN ('active','previous')"
    )
    |> Map.new(fn [state, id, version, date, count] ->
      {state, %{id: id, version: version, date_modified: date, article_count: count}}
    end)
  end

  def rollback(expected) when is_integer(expected) do
    exclusive(fn ->
      Repo.transact(fn ->
        case generations() do
          %{"active" => current, "previous" => %{id: ^expected}} ->
            rows("UPDATE wikipedia_snapshots SET state = 'switching' WHERE id = $1", [current.id])
            rows("UPDATE wikipedia_snapshots SET state = 'active' WHERE id = $1", [expected])
            rows("UPDATE wikipedia_snapshots SET state = 'previous' WHERE id = $1", [current.id])
            {:ok, :switched}

          _ ->
            {:error, :stale}
        end
      end)
      |> case do
        {:ok, :switched} -> :ok
        error -> error
      end
    end)
  end

  def rollback(_), do: {:error, :stale}

  def import!(path, info) do
    exclusive(fn -> load!(path, info, fn _ -> :ok end) end)
  end

  # Called under exclusive/1. The callback rechecks the source inside each
  # transaction, including the final pointer switch.
  def load!(path, %{record_count: count, version: version, date_modified: date}, check)
      when is_integer(count) and count > 0 and is_binary(version) and byte_size(version) > 0 do
    [[id, processed, expected, ^count, ^date, state]] =
      rows(
        """
        INSERT INTO wikipedia_snapshots (version, date_modified, record_count)
          VALUES ($1,$2,$3) ON CONFLICT (version) DO UPDATE SET version = EXCLUDED.version
          RETURNING id, processed, prefix_digest, record_count, date_modified, state
        """,
        [version, date, count]
      )

    if state in ["active", "previous"] do
      Map.fetch!(generations(), state)
    else
      # A rejected archive may contain valid-looking rows before a bad trailer.
      # Clear its inventory and orphan revisions atomically before reusing keys.
      {:ok, _} =
        Repo.transaction(
          fn ->
            discarded =
              rows(
                "DELETE FROM wikipedia_snapshots WHERE state='staging' AND id<>$1 RETURNING id",
                [id]
              )

            if discarded != [], do: prune!()
            rows("UPDATE wikipedia_snapshots SET state='staging' WHERE id=$1", [id])
          end,
          timeout: :infinity
        )

      rows("""
      CREATE TEMP TABLE IF NOT EXISTS wiki_batch (
        page_id bigint, revision_id bigint, title text, abstract text, qid text, body text, payload text
      ) ON COMMIT DELETE ROWS
      """)

      {lines, batch, _, _, digest} =
        Archive.stream!(path)
        |> Enum.reduce({0, [], 0, 0, <<>>}, fn line, {offset, batch, n, bytes, digest} ->
          if offset >= count, do: raise(ArgumentError, "unexpected Wikipedia record count")
          # Hash the line sequence so a resumed load cannot combine different bundles.
          next_digest = :crypto.hash(:sha256, [digest, line])

          if offset + 1 == processed and next_digest != expected,
            do: raise(ArgumentError, "Wikipedia checkpoint mismatch")

          cond do
            offset < processed ->
              {offset + 1, batch, n, bytes, next_digest}

            n >= @batch_rows or (bytes + byte_size(line) > @batch_bytes and n > 0) ->
              commit!(id, offset, batch, digest, check)
              {offset + 1, [line], 1, byte_size(line), next_digest}

            true ->
              {offset + 1, [line | batch], n + 1, bytes + byte_size(line), next_digest}
          end
        end)

      if lines != count, do: raise(ArgumentError, "incomplete Wikipedia snapshot")
      if batch != [], do: commit!(id, count, batch, digest, check)
      publish!(id, count, check)
    end
  end

  defp commit!(id, offset, batch, digest, check) do
    {:ok, :ok} =
      Repo.transaction(
        fn ->
          rows("TRUNCATE wiki_batch")

          stream =
            Ecto.Adapters.SQL.stream(Repo, "COPY wiki_batch FROM STDIN WITH (FORMAT binary)", [],
              log: false,
              timeout: :infinity
            )

          header = <<"PGCOPY\n", 255, "\r\n", 0, 0::32, 0::32>>

          Stream.concat([
            [header],
            Stream.map(Enum.reverse(batch), &encode/1),
            [<<-1::signed-16>>]
          ])
          |> Enum.into(stream)

          # The anti-join skips the generated search index on unchanged revisions.
          rows("""
          INSERT INTO wikipedia_articles (page_id, revision_id, title, abstract, qid, body, payload)
          SELECT b.* FROM (SELECT DISTINCT ON (page_id) * FROM wiki_batch
              ORDER BY page_id, revision_id DESC) b
          WHERE NOT EXISTS (SELECT FROM wikipedia_articles a WHERE a.page_id=b.page_id AND a.revision_id=b.revision_id)
          ON CONFLICT (page_id, revision_id) DO NOTHING
          """)

          rows(
            """
            INSERT INTO wikipedia_members (snapshot_id,page_id,revision_id,article_id)
            SELECT $1,b.page_id,b.revision_id,a.id FROM
              (SELECT page_id,max(revision_id) revision_id FROM wiki_batch GROUP BY page_id) b
              JOIN wikipedia_articles a USING (page_id,revision_id)
            ON CONFLICT (snapshot_id,page_id) DO UPDATE SET
              revision_id=EXCLUDED.revision_id, article_id=EXCLUDED.article_id
              WHERE wikipedia_members.revision_id < EXCLUDED.revision_id
            """,
            [id]
          )

          rows("UPDATE wikipedia_snapshots SET processed=$2, prefix_digest=$3 WHERE id=$1", [
            id,
            offset,
            digest
          ])

          check.(offset)
        end,
        timeout: :infinity
      )
  end

  defp encode(line) do
    a = Article.parse!(line)

    [
      <<7::16, 8::32, a.page_id::64, 8::32, a.revision_id::64>>,
      field(a.title),
      field(a.abstract),
      field(a.qid),
      field(a.body),
      field(line)
    ]
    |> IO.iodata_to_binary()
  end

  defp field(nil), do: <<-1::signed-32>>
  defp field(s), do: [<<byte_size(s)::32>>, s]

  defp publish!(id, count, check) do
    [[total]] = rows("SELECT count(*) FROM wikipedia_members WHERE snapshot_id=$1", [id])
    if total < 1 or total > count, do: raise(ArgumentError, "invalid Wikipedia inventory")
    stats = changes(id)

    {:ok, result} =
      Repo.transaction(fn ->
        check.(count)

        rows(
          "UPDATE wikipedia_snapshots SET state='retired' WHERE state='previous' OR (state='staging' AND id<>$1)",
          [id]
        )

        rows("UPDATE wikipedia_snapshots SET state='previous' WHERE state='active'")

        [[^id]] =
          rows(
            "UPDATE wikipedia_snapshots SET state='active', article_count=$2 WHERE id=$1 AND processed=record_count RETURNING id",
            [id, total]
          )

        Map.merge(generations()["active"], stats)
      end)

    result
  end

  defp changes(id) do
    [[added, updated, removed]] =
      rows(
        """
          SELECT count(*) FILTER (WHERE old.page_id IS NULL),
            count(*) FILTER (WHERE old.revision_id <> new.revision_id),
            count(*) FILTER (WHERE new.page_id IS NULL)
          FROM (SELECT page_id,revision_id FROM wikipedia_members WHERE snapshot_id =
            (SELECT id FROM wikipedia_snapshots WHERE state='active')) old
          FULL JOIN (SELECT page_id,revision_id FROM wikipedia_members WHERE snapshot_id=$1) new USING(page_id)
        """,
        [id]
      )

    %{added: added, updated: updated, removed: removed}
  end

  # Garbage collection is restartable and runs outside publication.
  def prune! do
    rows("DELETE FROM wikipedia_snapshots WHERE state='retired'")

    rows(
      "DELETE FROM wikipedia_articles a WHERE NOT EXISTS (SELECT FROM wikipedia_members m WHERE m.article_id=a.id)"
    )

    :ok
  end

  defp rows(statement, params \\ []) do
    Repo.query!(statement, params, timeout: :infinity, log: false).rows
  end
end
