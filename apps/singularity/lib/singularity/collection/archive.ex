defmodule Singularity.Collection.Archive do
  @moduledoc false
  import Ecto.Query
  alias Singularity.Collection.FetchRun
  alias Singularity.Collector.Page
  alias Singularity.Repo

  defmodule Body do
    @moduledoc false
    use Ecto.Schema

    schema "collection_bodies" do
      field :digest, :string
      field :bytes, :integer
      field :body, :binary, redact: true
    end
  end

  defmodule Record do
    @moduledoc false
    use Ecto.Schema

    schema "collection_pages" do
      field :fetch_run_id, :integer
      field :position, :integer
      field :body_id, :integer
      field :cursor, :map, redact: true
      field :cursor_key, :string
      field :validators, :map, redact: true
      field :cached, :boolean
      field :entries, :integer
    end
  end

  def digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
  def key(map), do: map |> :erlang.term_to_binary([:deterministic]) |> digest()

  def pages(run_id) do
    Repo.all(
      from p in Record,
        join: b in Body,
        on: p.body_id == b.id,
        where: p.fetch_run_id == ^run_id,
        order_by: p.position,
        limit: 100,
        select: %{
          position: p.position,
          digest: b.digest,
          bytes: b.bytes,
          cached: p.cached,
          entries: p.entries
        }
    )
  end

  def totals(id) do
    refs =
      from p in Record,
        join: r in FetchRun,
        on: r.id == p.fetch_run_id,
        where: r.source_id == ^id,
        select: p.body_id

    pages = Repo.aggregate(refs, :count)

    size =
      Repo.one(from b in Body, where: b.id in subquery(refs), select: coalesce(sum(b.bytes), 0))

    {pages, size}
  end

  def last_success(id, scope) do
    Repo.one(
      from r in FetchRun,
        where:
          r.source_id == ^id and r.scope == ^scope and
            r.status == "ok" and r.mode != "replay",
        order_by: [desc: r.id],
        limit: 1
    )
  end

  def cached(run) do
    if run.mode == "sync" do
      cursor_key = key(run.cursor)

      Repo.one(
        from p in Record,
          join: r in FetchRun,
          on: r.id == p.fetch_run_id,
          where:
            r.source_id == ^run.source_id and r.scope == ^run.scope and
              r.status == "ok" and r.mode != "replay" and p.cursor_key == ^cursor_key,
          order_by: [desc: r.id],
          limit: 1
      )
    end
  end

  def from_replay(run) do
    case Repo.get_by(Record, [fetch_run_id: run.replay_from, position: run.page_count + 1],
           log: false
         ) do
      %Record{cursor: cursor} = p when cursor == run.cursor -> read(p)
      _ -> {:error, :archive_cursor_mismatch}
    end
  end

  def read(nil), do: {:error, :uncached_response}

  def read(record) do
    with %Body{} = b <- Repo.get(Body, record.body_id, log: false),
         true <- digest(b.body) == b.digest do
      {:ok, %Page{body: b.body, validators: record.validators}, true}
    else
      _ -> {:error, :archive_corrupt}
    end
  end

  def seen?(run_id, cursor) do
    Repo.exists?(
      from p in Record, where: p.fetch_run_id == ^run_id and p.cursor_key == ^key(cursor)
    )
  end

  def store!(run, page, cached, count) do
    digest = digest(page.body)

    body =
      Repo.insert!(%Body{digest: digest, bytes: byte_size(page.body), body: page.body},
        on_conflict: :nothing,
        conflict_target: :digest,
        log: false
      )

    id = body.id || Repo.one!(from b in Body, where: b.digest == ^digest, select: b.id)

    validators =
      for {k, v} <- page.validators,
          k in ~w(etag last_modified),
          is_binary(v),
          byte_size(v) in 1..1024,
          not Regex.match?(~r/[[:cntrl:]]/, v),
          String.valid?(v),
          into: %{},
          do: {k, v}

    Repo.insert!(
      %Record{
        fetch_run_id: run.id,
        body_id: id,
        position: run.page_count + 1,
        cursor: run.cursor,
        cursor_key: key(run.cursor),
        validators: validators,
        cached: cached,
        entries: count
      },
      log: false
    )
  end

  def release_source!(id) do
    # Release only the bodies that belonged to this subscription. Locking the
    # referencing rows through the FK also protects references made concurrently.
    ids =
      Repo.all(
        from p in Record,
          join: r in FetchRun,
          on: p.fetch_run_id == r.id,
          where: r.source_id == ^id,
          distinct: true,
          select: p.body_id
      )

    Repo.delete_all(
      from p in Record,
        where:
          p.fetch_run_id in subquery(from r in FetchRun, where: r.source_id == ^id, select: r.id)
    )

    Repo.delete_all(
      from b in Body,
        where: b.id in ^ids and b.id not in subquery(from p in Record, select: p.body_id)
    )
  end
end
