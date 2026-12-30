defmodule Singularity.Knowledge do
  @moduledoc "Knowledge items, their labels and source records."

  import Ecto.Query

  require Logger

  alias Singularity.Collector.{Entry, Result}

  alias Singularity.Knowledge.{
    Address,
    Books,
    Changes,
    FetchDetailsWorker,
    FetchReadmeWorker,
    Item,
    ItemChange,
    ItemSource,
    Label,
    Labels,
    Observation,
    TextDiff
  }

  alias Singularity.Repo
  alias Singularity.Sources.Source

  @topic "knowledge"
  @project "software_project"
  @rfc "ietf_rfc"

  # A project's title, summary and attributes come from GitHub details; collected values only
  # seed new items. Other kinds take the collected values as authoritative.
  @replace_on_conflict [:last_seen_at, :updated_at]
  @authoritative_fields [:title, :url, :summary, :published_at, :attributes]
  # Content can be large; upserts never send it back.
  @returning Item.__schema__(:fields) -- [:content]
  @details_ttl_seconds 24 * 60 * 60
  # A project no source keeps any more is deleted this long after it left the last one.
  @removal_grace_days 30
  # A complete list (thousands of stars) is written in one transaction.
  @record_timeout :timer.minutes(10)
  @readme_ttl_days 30
  @instruction_max_length 20_000

  @doc """
  Upserts items and inserts one observation per entry (for the entry's period,
  else the result's), atomically, for the collection run `fetch_run_id`. Every
  item is kept by the source. Trending entries add a `trending:<since>` label.
  Entries carrying `details` store them; other software projects without fresh
  details get a fetch queued.

  Kinds other than software projects take the collected values as authoritative.
  An entry's `content_path` becomes the item's content when its text changed;
  `labels` replaces its automatic labels.

  For a complete result (with nothing skipped), items the source kept but no
  longer lists leave it; one that no source keeps any more is due for removal
  #{@removal_grace_days} days later.

  The run's changes are recorded as `item_changes`: items the source started
  keeping (`added`), whose authoritative fields or content changed (`updated`),
  and that left it (`removed`).
  """
  @spec record(Source.t(), Result.t(), DateTime.t(), integer()) ::
          {:ok,
           %{
             count: non_neg_integer(),
             added: non_neg_integer(),
             updated: non_neg_integer(),
             removed: non_neg_integer()
           }}
          | {:error, term()}
  def record(%Source{} = source, %Result{} = result, %DateTime{} = now, fetch_run_id) do
    record_page(source, result, now, fetch_run_id, nil, false)
  end

  @doc false
  def record_page(source, result, now, fetch_run_id, page_id, replay?) do
    now = DateTime.truncate(now, :second)

    Repo.transaction(
      fn ->
        before = tracked_state(result.entries)

        {items, updates} =
          Enum.map_reduce(result.entries, [], fn entry, updates ->
            previous = Map.get(before, {entry.item_kind, entry.external_id})
            content = content_change(entry, previous)
            item = upsert_item!(entry, now, content)
            insert_observation!(item, source, entry.period || result.period, entry, now)
            add_trending_label!(item, entry, now)
            sync_entry_labels!(item, entry, now)
            if not replay? or entry.details != nil, do: keep_details!(item, entry, now)

            {item, prepend_update(updates, item, entry, previous, content)}
          end)

        item_ids = Enum.map(items, & &1.id)
        added_ids = keep!(item_ids, source.id, now)

        if page_id do
          item_ids
          |> Enum.map(&%{fetch_run_id: fetch_run_id, page_id: page_id, item_id: &1})
          |> Enum.chunk_every(1000)
          |> Enum.each(&Repo.insert_all("collection_members", &1))
        end

        removed_ids =
          if result.complete and result.skipped == 0 and not replay? do
            listed =
              if page_id do
                Repo.all(
                  from m in "collection_members",
                    where: m.fetch_run_id == ^fetch_run_id,
                    select: m.item_id
                )
              else
                item_ids
              end

            leave!(source.id, listed, now)
          else
            []
          end

        added = MapSet.new(added_ids)
        updates = Enum.reject(updates, &MapSet.member?(added, &1.item_id))
        by_id = Map.new(items, &{&1.id, &1})

        insert_changes!(
          fetch_run_id,
          Enum.map(added_ids, &change_row(Map.fetch!(by_id, &1), "added")) ++
            updates ++ Enum.map(removed_items(removed_ids), &change_row(&1, "removed")),
          now
        )

        %{
          count: length(result.entries),
          added: length(added_ids),
          updated: length(updates),
          removed: length(removed_ids)
        }
      end,
      timeout: @record_timeout
    )
  end

  # Values of existing items that changes are measured against: authoritative
  # fields and the md5 of the content, for entries of non-project kinds or with content.
  defp tracked_state(entries) do
    entries
    |> Enum.filter(&(&1.item_kind != @project or &1.content_path != nil or &1.content != nil))
    |> Enum.group_by(& &1.item_kind, & &1.external_id)
    |> Enum.flat_map(fn {kind, external_ids} ->
      Item
      |> where([i], i.kind == ^kind and i.external_id in ^external_ids)
      |> select([i], %{
        kind: i.kind,
        external_id: i.external_id,
        title: i.title,
        url: i.url,
        summary: i.summary,
        published_at: i.published_at,
        attributes: i.attributes,
        id: i.id,
        content_md5: fragment("md5(?)", i.content)
      })
      |> Repo.all()
    end)
    |> Map.new(&{{&1.kind, &1.external_id}, &1})
  end

  defp sync_entry_labels!(_item, %Entry{labels: nil}, _now), do: :ok

  defp sync_entry_labels!(item, %Entry{labels: labels}, now),
    do: sync_auto_labels!(item.id, labels, now)

  # Supply changed text to the original upsert. The revision trigger must see
  # the full record, never an intermediate version with stale or missing text.
  defp content_change(%Entry{content: text}, previous) when is_binary(text),
    do: compare_content(text, previous)

  defp content_change(%Entry{content_path: nil}, _previous), do: :unchanged

  defp content_change(%Entry{content_path: path, external_id: key}, previous) do
    case File.read(path) do
      {:ok, bytes} ->
        compare_content(bytes, previous)

      {:error, reason} ->
        Logger.warning("content of #{key} not read from #{path}: #{inspect(reason)}")
        :unchanged
    end
  end

  defp compare_content(bytes, previous) do
    text = to_text(bytes)
    digest = :crypto.hash(:md5, text) |> Base.encode16(case: :lower)
    previous_md5 = previous && previous.content_md5

    if digest == previous_md5 do
      :unchanged
    else
      old =
        if previous_md5,
          do:
            Repo.one(from(i in Item, where: i.id == ^previous.id, select: i.content), log: false)

      {:changed, old, text}
    end
  end

  # Stored text is valid UTF-8 without NUL bytes (Postgres text cannot hold them);
  # other bytes are read as Latin-1, as in a few early RFCs.
  defp to_text(bytes) do
    text = if String.valid?(bytes), do: bytes, else: :unicode.characters_to_binary(bytes, :latin1)
    String.replace(text, <<0>>, "")
  end

  # New items are reported as added, not updated.
  defp prepend_update(updates, _item, _entry, nil, _content), do: updates

  defp prepend_update(updates, item, entry, previous, content) do
    fields = if entry.item_kind == @project, do: %{}, else: Changes.fields(previous, item)

    content_diff =
      case content do
        {:changed, old, new} -> TextDiff.unified(old || "", new)
        :unchanged -> nil
      end

    if fields == %{} and content_diff in [nil, ""],
      do: updates,
      else: [
        %{change_row(item, "updated") | fields: fields, content_diff: content_diff} | updates
      ]
  end

  defp change_row(item, change) do
    %{
      item_id: item.id,
      kind: item.kind,
      external_id: item.external_id,
      title: item.title,
      change: change,
      fields: %{},
      content_diff: nil
    }
  end

  defp removed_items([]), do: []

  defp removed_items(ids) do
    Item
    |> where([i], i.id in ^ids)
    |> select([i], struct(i, [:id, :kind, :external_id, :title]))
    |> Repo.all()
  end

  defp insert_changes!(fetch_run_id, rows, now) do
    rows
    |> Enum.map(&Map.merge(&1, %{fetch_run_id: fetch_run_id, inserted_at: now}))
    |> Enum.chunk_every(1000)
    |> Enum.each(&Repo.insert_all(ItemChange, &1))
  end

  defp keep_details!(%Item{kind: "article"} = item, _entry, now),
    do: Singularity.Knowledge.Library.enqueue_article!(item, now)

  defp keep_details!(item, %Entry{details: nil}, now), do: maybe_enqueue_details!(item, now)
  defp keep_details!(item, %Entry{details: details}, now), do: apply_details!(item, details, now)

  # The source (nil = by hand) keeps these items: rows are created or reopened,
  # and a pending removal is called off. Returns the ids it did not keep before.
  defp keep!(item_ids, source_id, now) do
    item_ids = Enum.uniq(item_ids)

    kept_before =
      ItemSource
      |> where([s], s.item_id in ^item_ids and is_nil(s.removed_at))
      |> where(^source_condition(source_id))
      |> select([s], s.item_id)
      |> Repo.all()
      |> MapSet.new()

    item_ids
    |> Enum.map(
      &%{item_id: &1, source_id: source_id, added_at: now, inserted_at: now, updated_at: now}
    )
    |> Enum.chunk_every(1000)
    |> Enum.each(
      &Repo.insert_all(ItemSource, &1,
        on_conflict: [set: [removed_at: nil, updated_at: now]],
        conflict_target: [:item_id, :source_id]
      )
    )

    Item
    |> where([i], i.id in ^item_ids and not is_nil(i.removal_due_at))
    |> Repo.update_all(set: [removal_due_at: nil, updated_at: now])

    Enum.reject(item_ids, &MapSet.member?(kept_before, &1))
  end

  defp source_condition(nil), do: dynamic([s], is_nil(s.source_id))
  defp source_condition(source_id), do: dynamic([s], s.source_id == ^source_id)

  defp leave!(source_id, listed_ids, now) do
    {_count, left_ids} =
      ItemSource
      |> where([s], s.source_id == ^source_id and is_nil(s.removed_at))
      |> where([s], s.item_id not in ^listed_ids)
      |> select([s], s.item_id)
      |> Repo.update_all(set: [removed_at: now, updated_at: now])

    kept = from(s in ItemSource, where: is_nil(s.removed_at), select: s.item_id)

    Item
    |> where([i], i.id in ^left_ids and i.id not in subquery(kept))
    |> Repo.update_all(
      set: [removal_due_at: DateTime.add(now, @removal_grace_days, :day), updated_at: now]
    )

    left_ids
  end

  @doc "The sources that added the item (`source` nil = by hand), oldest first."
  @spec list_item_sources(integer()) :: [ItemSource.t()]
  def list_item_sources(item_id) do
    ItemSource
    |> where(item_id: ^item_id)
    |> order_by(asc: :added_at, asc: :id)
    |> preload(:source)
    |> Repo.all()
  end

  @doc "Deletes the projects whose removal is due. Returns how many were deleted."
  @spec purge_removed(DateTime.t()) :: non_neg_integer()
  def purge_removed(%DateTime{} = now \\ DateTime.utc_now()) do
    kept = from(s in ItemSource, where: is_nil(s.removed_at), select: s.item_id)

    {count, _rows} =
      Item
      |> where([i], i.id not in subquery(kept))
      |> where([i], not is_nil(i.removal_due_at) and i.removal_due_at <= ^now)
      |> Repo.delete_all()

    count
  end

  defp add_trending_label!(
         %Item{} = item,
         %Entry{observation_attributes: %{"since" => since}},
         now
       )
       when is_binary(since) and since != "" do
    Repo.insert_all(Label, [auto_label_row(item.id, "trending:" <> since, now)],
      on_conflict: :nothing,
      conflict_target: [:item_id, :name]
    )

    :ok
  end

  defp add_trending_label!(_item, _entry, _now), do: :ok

  defp maybe_enqueue_details!(%Item{kind: @project} = item, now) do
    if details_stale?(item, now) do
      {:ok, _job} = enqueue_details(item.id)
    end

    :ok
  end

  defp maybe_enqueue_details!(_item, _now), do: :ok

  defp details_stale?(%Item{details_fetched_at: nil}, _now), do: true

  defp details_stale?(%Item{details_fetched_at: fetched_at}, now),
    do: DateTime.diff(now, fetched_at) >= @details_ttl_seconds

  defp upsert_item!(%Entry{} = entry, now, content) do
    fields =
      case content do
        :unchanged -> []
        {:changed, _, text} -> [content: text, content_updated_at: now]
      end

    %Item{}
    |> Item.changeset(%{
      kind: entry.item_kind,
      external_id: entry.external_id,
      title: entry.title,
      url: entry.url,
      summary: entry.summary,
      published_at: entry.published_at,
      attributes: entry.item_attributes,
      first_seen_at: now,
      last_seen_at: now
    })
    |> Ecto.Changeset.change(fields)
    |> Repo.insert!(
      log: fields == [],
      on_conflict: {:replace, replace_on_conflict(entry.item_kind) ++ Keyword.keys(fields)},
      conflict_target: [:kind, :external_id],
      returning: @returning
    )
  end

  defp replace_on_conflict("article"), do: @replace_on_conflict
  defp replace_on_conflict(@project), do: @replace_on_conflict
  defp replace_on_conflict(_kind), do: @replace_on_conflict ++ @authoritative_fields

  defp insert_observation!(%Item{} = item, %Source{} = source, period, %Entry{} = entry, now) do
    %Observation{}
    |> Observation.changeset(%{
      item_id: item.id,
      source_id: source.id,
      period: period,
      observed_at: now,
      rank: entry.rank,
      attributes: entry.observation_attributes,
      raw: entry.raw
    })
    |> Repo.insert!(on_conflict: :nothing, conflict_target: [:source_id, :item_id, :period])
  end

  def list_observations(item_id) do
    Observation
    |> where(item_id: ^item_id)
    |> order_by(desc: :observed_at, desc: :id)
    |> preload(:source)
    |> Repo.all()
  end

  @doc "Subscribes the caller to `{:project_updated, item_id}` messages."
  def subscribe, do: Phoenix.PubSub.subscribe(Singularity.PubSub, @topic)

  defp broadcast_project(item_id),
    do: Phoenix.PubSub.broadcast(Singularity.PubSub, @topic, {:project_updated, item_id})

  @doc """
  Searches across item kinds and returns `{items, more?}`. The query is trimmed
  and nonempty. Matching metadata ranks before matches in stored text.
  """
  @spec search_items(String.t(), pos_integer(), pos_integer()) :: {[Item.t()], boolean()}
  defdelegate search_items(q, page, per_page), to: Singularity.Knowledge.Search, as: :search
  defdelegate search_items(q, page, per_page, mode), to: Singularity.Knowledge.Search, as: :search

  @doc """
  Software projects with labels preloaded. Options: `:label`, `:status`
  (`:active` or `:deprecated`), `:q` (ILIKE on
  owner/repo and description), `:sort` (`:recent` or `:stars`), `:page`
  (default 1) and `:per_page` (default 30).
  """
  @spec list_projects(keyword()) :: [Item.t()]
  def list_projects(opts \\ []) do
    page = max(Keyword.get(opts, :page, 1), 1)
    per_page = Keyword.get(opts, :per_page, 30)

    filtered_projects(opts)
    |> sort_projects(Keyword.get(opts, :sort, :recent))
    |> limit(^per_page)
    |> offset(^((page - 1) * per_page))
    |> preload(labels: ^labels_query())
    |> Repo.all()
  end

  defp projects_query, do: where(Item, [i], i.kind == ^@project)
  defp labels_query, do: order_by(Label, asc: :name)

  defp filtered_projects(opts) do
    projects_query()
    |> filter_label(opts[:label])
    |> filter_status(opts[:status])
    |> search(opts[:q])
  end

  defp filter_status(query, :deprecated), do: where(query, ^deprecated_condition())

  defp filter_status(query, :active),
    do: where(query, ^dynamic([i], not (^deprecated_condition())))

  defp filter_status(query, _all), do: query

  defp deprecated_condition do
    dynamic(
      [i],
      not is_nil(i.deprecated_at) or
        fragment("coalesce((?->>'archived')::boolean, false)", i.attributes)
    )
  end

  defp filter_label(query, label) when label in [nil, ""], do: query

  defp filter_label(query, label) do
    tagged = from(l in Label, where: l.name == ^label, select: l.item_id)
    where(query, [i], i.id in subquery(tagged))
  end

  defp search(query, q) when q in [nil, ""], do: query

  defp search(query, q) do
    pattern = "%" <> escape_like(String.trim(q)) <> "%"

    where(
      query,
      [i],
      ilike(i.title, ^pattern) or ilike(i.external_id, ^pattern) or ilike(i.summary, ^pattern)
    )
  end

  defp escape_like(text), do: String.replace(text, ~r/[\\%_]/, "\\\\\\0")

  defp sort_projects(query, :stars) do
    order_by(query, [i],
      desc_nulls_last: fragment("(?->>'stars')::bigint", i.attributes),
      desc: i.id
    )
  end

  defp sort_projects(query, _recent), do: order_by(query, [i], desc: i.first_seen_at, desc: i.id)

  @spec count_projects(keyword()) :: non_neg_integer()
  def count_projects(opts \\ []), do: Repo.aggregate(filtered_projects(opts), :count)

  @doc "Projects added at or after `since` (the Overview's \"added this week\")."
  @spec count_projects_since(DateTime.t()) :: non_neg_integer()
  def count_projects_since(%DateTime{} = since),
    do: projects_query() |> where([i], i.first_seen_at >= ^since) |> Repo.aggregate(:count)

  @spec recent_projects(pos_integer()) :: [Item.t()]
  def recent_projects(limit) do
    projects_query()
    |> order_by([i], desc: i.first_seen_at, desc: i.id)
    |> limit(^limit)
    |> preload(labels: ^labels_query())
    |> Repo.all()
  end

  def get_project!(id), do: projects_query() |> preload(labels: ^labels_query()) |> Repo.get!(id)
  def get_project(id), do: Repo.get(projects_query(), id)

  @doc """
  IETF RFCs with labels preloaded, highest number first. Options: `:q` (a
  number matches exactly, other text ILIKE on the title), `:label`, `:page`
  (default 1) and `:per_page` (default 50). Content is not loaded.
  """
  @spec list_rfcs(keyword()) :: [Item.t()]
  def list_rfcs(opts \\ []) do
    page = max(Keyword.get(opts, :page, 1), 1)
    per_page = Keyword.get(opts, :per_page, 50)

    opts
    |> rfcs_query()
    |> order_by([i], desc: fragment("(?->>'number')::integer", i.attributes), desc: i.id)
    |> limit(^per_page)
    |> offset(^((page - 1) * per_page))
    |> select([i], struct(i, ^@returning))
    |> preload(labels: ^labels_query())
    |> Repo.all()
  end

  @doc "How many RFCs `list_rfcs/1` would list across all pages."
  @spec count_rfcs(keyword()) :: non_neg_integer()
  def count_rfcs(opts \\ []), do: opts |> rfcs_query() |> Repo.aggregate(:count)

  defp rfcs_query(opts) do
    Item
    |> where([i], i.kind == ^@rfc)
    |> filter_label(opts[:label])
    |> search_rfcs(opts[:q])
  end

  defp search_rfcs(query, q) when q in [nil, ""], do: query

  defp search_rfcs(query, q) do
    q = q |> String.trim() |> String.replace(~r/^rfc\s*/i, "")

    case Integer.parse(q) do
      {number, ""} ->
        where(query, [i], i.external_id == ^"rfc#{number}")

      _text ->
        pattern = "%" <> escape_like(q) <> "%"
        where(query, [i], ilike(i.title, ^pattern))
    end
  end

  @doc "The RFC with this number, labels preloaded."
  @spec get_rfc!(pos_integer()) :: Item.t()
  def get_rfc!(number) when is_integer(number) do
    Item
    |> where(kind: ^@rfc, external_id: ^"rfc#{number}")
    |> preload(labels: ^labels_query())
    |> Repo.one!()
  end

  @doc "`%{external_id => item}` for the RFCs among `external_ids` that exist (without content)."
  @spec get_rfcs_by_external_ids([String.t()]) :: %{String.t() => Item.t()}
  def get_rfcs_by_external_ids([]), do: %{}

  def get_rfcs_by_external_ids(external_ids) do
    Item
    |> where([i], i.kind == ^@rfc and i.external_id in ^external_ids)
    |> select([i], struct(i, ^@returning))
    |> Repo.all()
    |> Map.new(&{&1.external_id, &1})
  end

  defdelegate history!(id, page), to: Singularity.Knowledge.History, as: :overview!
  defdelegate link_items(from_id, to_id), to: Singularity.Knowledge.History, as: :link
  defdelegate unlink_item(id, link_id), to: Singularity.Knowledge.History, as: :unlink
  defdelegate item_version(id, revision), to: Singularity.Knowledge.History, as: :version

  defdelegate restore_version(id, revision, expected),
    to: Singularity.Knowledge.History,
    as: :restore

  @doc false
  def retain_items!(ids), do: keep!(ids, nil, DateTime.truncate(DateTime.utc_now(), :second))

  defdelegate embedding_status(), to: Singularity.Knowledge.EmbeddingProfiles
  defdelegate save_embedding_profile(attrs), to: Singularity.Knowledge.EmbeddingProfiles
  defdelegate remove_embedding_profile(id), to: Singularity.Knowledge.EmbeddingProfiles
  defdelegate activate_embedding_profile(id), to: Singularity.Knowledge.EmbeddingProfiles
  defdelegate test_embedding_profile(id), to: Singularity.Knowledge.EmbeddingProfiles
  defdelegate reindex_embeddings(id), to: Singularity.Knowledge.EmbeddingProfiles

  defdelegate wikipedia_status(), to: Singularity.Wikipedia.Reader, as: :status
  defdelegate wikipedia_articles(query, page), to: Singularity.Wikipedia.Reader, as: :articles
  defdelegate wikipedia_article!(id), to: Singularity.Wikipedia.Reader, as: :article!

  defdelegate software_items(query, kind, page), to: Singularity.Knowledge.Software
  defdelegate software_item!(id), to: Singularity.Knowledge.Software

  defdelegate agent_search(args), to: Singularity.Knowledge.Reader, as: :search
  defdelegate agent_read(args), to: Singularity.Knowledge.Reader, as: :read

  defdelegate document_upload_limit(), to: Singularity.Knowledge.Library
  defdelegate document_extensions(), to: Singularity.Knowledge.Library
  defdelegate upload_document(path, filename), to: Singularity.Knowledge.Library
  defdelegate bookmark(url), to: Singularity.Knowledge.Library
  defdelegate library_items(page), to: Singularity.Knowledge.Library
  defdelegate library_item!(id), to: Singularity.Knowledge.Library
  defdelegate download_document(id), to: Singularity.Knowledge.Library
  defdelegate refresh_library_item(id), to: Singularity.Knowledge.Library
  defdelegate backfill_pdf_locations(), to: Singularity.Knowledge.Library
  defdelegate subscribe_library_item(id), to: Singularity.Knowledge.Library

  defdelegate book_upload_limit(), to: Books
  defdelegate queue_book_import(location), to: Books
  defdelegate list_book_imports(), to: Books
  defdelegate upload_book(path, filename), to: Books
  defdelegate upload_book(path, filename, now), to: Books
  defdelegate import_staged_book(path, filename), to: Books
  defdelegate list_books(page, per_page), to: Books
  defdelegate list_books(page, per_page, query), to: Books
  defdelegate book_cover(book), to: Books
  defdelegate edit_book(id, attrs), to: Books
  defdelegate backfill_book_content(), to: Books
  defdelegate get_book(id), to: Books
  defdelegate get_book!(id), to: Books
  defdelegate book_file(book), to: Books
  defdelegate subscribe_book(id), to: Books
  defdelegate retry_book_metadata(id), to: Books
  defdelegate reconcile_book_files(), to: Books
  defdelegate reconcile_book_files(opts), to: Books
  defdelegate update_book_metadata(book, status), to: Books
  defdelegate update_book_metadata(book, status, fields), to: Books

  @doc false
  def record_manual_item!(%Item{} = item, now) do
    insert_manual_observation!(item, now)
    keep!([item.id], nil, now)
  end

  @doc "The item's recorded changes, newest first, with their runs."
  @spec list_item_changes(integer()) :: [ItemChange.t()]
  def list_item_changes(item_id) do
    ItemChange
    |> where(item_id: ^item_id)
    |> order_by(desc: :inserted_at, desc: :id)
    |> preload(:fetch_run)
    |> Repo.all()
  end

  @doc "`{name, project_count}` for the most used labels."
  @spec top_labels(pos_integer()) :: [{String.t(), pos_integer()}]
  def top_labels(limit) do
    Label
    |> join(:inner, [l], i in Item, on: i.id == l.item_id and i.kind == ^@project)
    |> group_by([l], l.name)
    |> order_by([l], desc: count(l.id), asc: l.name)
    |> limit(^limit)
    |> select([l], {l.name, count(l.id)})
    |> Repo.all()
  end

  def count_by_kind,
    do: Repo.all(from i in Item, group_by: i.kind, select: {i.kind, count(i.id)}) |> Map.new()

  def count_items_since(since),
    do: Repo.aggregate(from(i in Item, where: i.first_seen_at >= ^since), :count)

  def recent_materials(limit) do
    from(i in Item,
      where: i.kind != ^@project,
      order_by: [desc: i.first_seen_at, desc: i.id],
      limit: ^limit,
      select: struct(i, [:id, :kind, :external_id, :title, :first_seen_at])
    )
    |> Repo.all()
  end

  @doc "Knowledge additions, newest first, with the source of the first record (nil = manual)."
  @spec list_additions(pos_integer()) :: [
          %{at: DateTime.t(), item: Item.t(), source: Source.t() | nil}
        ]
  def list_additions(limit) do
    first_records =
      Observation
      |> distinct([o], o.item_id)
      |> order_by([o], asc: o.item_id, asc: o.observed_at, asc: o.id)
      |> select([o], %{item_id: o.item_id, source_id: o.source_id})

    Item
    |> join(:left, [i], f in subquery(first_records), on: f.item_id == i.id)
    |> join(:left, [i, f], s in Source, on: s.id == f.source_id)
    |> order_by([i], desc: i.first_seen_at, desc: i.id)
    |> limit(^limit)
    |> select([i, f, s], %{
      at: i.first_seen_at,
      item: struct(i, [:id, :kind, :external_id, :title]),
      source: s
    })
    |> Repo.all()
  end

  @doc "Adds a manual label; an automatic label with the same name becomes manual."
  @spec add_label(Item.t(), String.t()) :: {:ok, Label.t()} | {:error, Ecto.Changeset.t()}
  def add_label(%Item{} = item, name) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    result =
      Repo.transact(fn ->
        lock_item!(item.id)
        changeset = Label.changeset(%Label{}, %{item_id: item.id, name: name, origin: "manual"})

        with {:ok, label} <-
               Repo.insert(changeset,
                 on_conflict: [set: [origin: "manual", updated_at: now]],
                 conflict_target: [:item_id, :name],
                 returning: true
               ) do
          keep!([item.id], nil, now)
          {:ok, label}
        end
      end)

    if match?({:ok, _}, result), do: broadcast_project(item.id)
    result
  end

  defp lock_item!(id),
    do: Repo.one!(from i in Item, where: i.id == ^id, select: i.id, lock: "FOR UPDATE")

  @doc "Removes a manual label. Automatic labels belong to the system."
  @spec remove_label(Item.t(), String.t()) :: :ok | {:error, :auto_label | :not_found}
  def remove_label(%Item{} = item, name) do
    case Repo.get_by(Label, item_id: item.id, name: Label.normalize_name(name)) do
      nil ->
        {:error, :not_found}

      %Label{origin: "auto"} ->
        {:error, :auto_label}

      %Label{} = label ->
        Repo.delete!(label)
        broadcast_project(item.id)
        :ok
    end
  end

  @manual_project_types %{name: :string, address: :string}

  @doc "A changeset for the manual \"Add project\" form: a name and a repository address."
  @spec change_manual_project(map()) :: Ecto.Changeset.t()
  def change_manual_project(attrs \\ %{}) do
    {%{}, @manual_project_types}
    |> Ecto.Changeset.cast(attrs, Map.keys(@manual_project_types))
    |> Ecto.Changeset.validate_required([:name, :address])
    |> Ecto.Changeset.validate_length(:name, max: 200)
    |> Ecto.Changeset.validate_change(:address, fn :address, address ->
      case Address.normalize(address) do
        {:ok, _address} -> []
        {:error, :unsupported_address} -> [address: "is not a repository address"]
      end
    end)
  end

  @doc """
  Adds a software project by hand from a name and any git repository address.
  The name becomes the title and is kept when details are fetched. A new project
  gets a manual source record; a GitHub project also gets a queued details
  fetch, another host gets a `host:<host>` label. A known project is returned
  unchanged as `{:existing, item}`; its manual source record is still written
  (once per day).
  """
  @spec add_project(map(), DateTime.t()) ::
          {:ok, Item.t()} | {:existing, Item.t()} | {:error, Ecto.Changeset.t()}
  def add_project(attrs, now \\ DateTime.utc_now()) do
    now = DateTime.truncate(now, :second)
    changeset = change_manual_project(attrs)

    with {:ok, %{name: name, address: address}} <-
           Ecto.Changeset.apply_action(changeset, :insert),
         {:ok, normalized} = Address.normalize(address),
         {:ok, outcome} <-
           Repo.transaction(fn -> find_or_create_project(normalized, String.trim(name), now) end) do
      case outcome do
        {:created, item} ->
          broadcast_project(item.id)
          {:ok, item}

        {:existing, item} ->
          {:existing, item}
      end
    else
      {:error, %Ecto.Changeset{data: %Item{}}} ->
        {:error,
         Ecto.Changeset.add_error(
           %{changeset | action: :insert},
           :address,
           "could not be added"
         )}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc "Whether the project's details can be fetched automatically (GitHub only)."
  @spec details_supported?(Item.t()) :: boolean()
  def details_supported?(%Item{external_id: external_id}),
    do: String.starts_with?(external_id, "github.com/")

  @doc """
  Projects added by hand, most recently added first, with `manual_added_at`
  (the latest manual record) and their labels.
  """
  @spec list_manual_projects(pos_integer()) :: [%{item: Item.t(), manual_added_at: DateTime.t()}]
  def list_manual_projects(limit) do
    latest_manual =
      Observation
      |> where([o], is_nil(o.source_id))
      |> group_by([o], o.item_id)
      |> select([o], %{item_id: o.item_id, at: max(o.observed_at)})

    projects_query()
    |> join(:inner, [i], m in subquery(latest_manual), on: m.item_id == i.id)
    |> order_by([i, m], desc: m.at, desc: i.id)
    |> limit(^limit)
    |> preload(labels: ^labels_query())
    |> select([i, m], %{item: i, manual_added_at: m.at})
    |> Repo.all()
  end

  defp find_or_create_project(%{external_id: external_id} = address, name, now) do
    case Repo.get_by(Item, kind: @project, external_id: external_id) do
      %Item{} = item ->
        insert_manual_observation!(item, now)
        keep!([item.id], nil, now)
        {:existing, item}

      nil ->
        case insert_project(address, name, now) do
          {:ok, item} ->
            insert_manual_observation!(item, now)
            keep!([item.id], nil, now)
            after_manual_insert!(item, address, now)
            {:created, item}

          {:error, changeset} ->
            Repo.rollback(changeset)
        end
    end
  end

  defp after_manual_insert!(item, %{github?: true}, _now) do
    {:ok, _job} = enqueue_details(item.id)
    {:ok, _job} = enqueue_readme(item.id)
    :ok
  end

  defp after_manual_insert!(item, %{host: host}, now),
    do: sync_auto_labels!(item.id, ["host:" <> String.downcase(host)], now)

  defp insert_project(%{external_id: external_id, url: url}, name, now) do
    %Item{}
    |> Item.changeset(%{
      kind: @project,
      external_id: external_id,
      title: name,
      custom_title: true,
      url: url,
      first_seen_at: now,
      last_seen_at: now
    })
    |> Repo.insert()
  end

  defp insert_manual_observation!(%Item{} = item, now) do
    %Observation{}
    |> Observation.changeset(%{
      item_id: item.id,
      period: now |> DateTime.to_date() |> Date.to_iso8601(),
      observed_at: now,
      attributes: %{"via" => "manual"}
    })
    |> Repo.insert!(on_conflict: :nothing, conflict_target: [:source_id, :item_id, :period])
  end

  @doc """
  Queues a GitHub details fetch; at most one is incomplete per project.
  Projects on other hosts have no automatic details.
  """
  @spec enqueue_details(integer()) ::
          {:ok, Styx.Job.t()} | {:error, :details_unsupported | term()}
  def enqueue_details(item_id) when is_integer(item_id) do
    case get_project(item_id) do
      %Item{} = item ->
        if details_supported?(item),
          do: %{item_id: item_id} |> FetchDetailsWorker.new() |> Styx.insert(),
          else: {:error, :details_unsupported}

      nil ->
        {:error, :not_found}
    end
  end

  @doc "Stores fetched GitHub details, clears the last error and recomputes automatic labels."
  @spec put_details(Item.t(), Singularity.GitHub.details(), DateTime.t()) :: {:ok, Item.t()}
  def put_details(%Item{} = item, details, %DateTime{} = now) do
    now = DateTime.truncate(now, :second)

    {:ok, item} = Repo.transaction(fn -> apply_details!(item, details, now) end)
    broadcast_project(item.id)
    {:ok, item}
  end

  defp apply_details!(%Item{} = item, %{attributes: attributes} = details, now) do
    # Automatic refreshes must retain the subscription's access policy. If two
    # subscriptions share a project, only the explicitly authenticated one may
    # use credentials. Ordinary background jobs stay anonymous.
    attributes =
      item.attributes
      |> Map.take(~w(collector_access provider path repository))
      |> Map.merge(attributes)

    attributes =
      if item.attributes["collector_access"] == "public",
        do: Map.put(attributes, "collector_access", "public"),
        else: attributes

    item =
      item
      |> Ecto.Changeset.change(
        title: if(item.custom_title, do: item.title, else: details.title || item.title),
        summary: details.summary,
        attributes: attributes,
        details_fetched_at: now,
        details_error: nil
      )
      |> Repo.update!()

    names = Labels.auto_labels(attributes, observation_sinces(item.id))
    sync_auto_labels!(item.id, names, now)
    item
  end

  @doc "Queues a README fetch (GitHub projects only); at most one is incomplete per project."
  @spec enqueue_readme(integer()) ::
          {:ok, Styx.Job.t()} | {:error, :details_unsupported | :not_found | term()}
  def enqueue_readme(item_id) when is_integer(item_id) do
    case get_project(item_id) do
      %Item{} = item ->
        if details_supported?(item),
          do: %{item_id: item_id} |> FetchReadmeWorker.new() |> Styx.insert(),
          else: {:error, :details_unsupported}

      nil ->
        {:error, :not_found}
    end
  end

  @doc """
  Queues README fetches for up to `limit` GitHub projects whose README was
  never fetched or is older than #{@readme_ttl_days} days, never-fetched first.
  Returns how many were queued.
  """
  @spec enqueue_stale_readmes(DateTime.t(), pos_integer()) :: non_neg_integer()
  def enqueue_stale_readmes(%DateTime{} = now, limit) do
    stale_before = DateTime.add(now, -@readme_ttl_days, :day)

    projects_query()
    |> where([i], like(i.external_id, "github.com/%"))
    |> where([i], is_nil(i.readme_fetched_at) or i.readme_fetched_at < ^stale_before)
    |> order_by([i], asc_nulls_first: i.readme_fetched_at, asc: i.id)
    |> limit(^limit)
    |> select([i], i.id)
    |> Repo.all()
    # One insert per job: uniqueness keeps a project's pending fetch single.
    |> Enum.map(fn id ->
      {:ok, _job} = %{item_id: id} |> FetchReadmeWorker.new() |> Styx.insert()
    end)
    |> length()
  end

  @doc "Stores the fetched README; `nil` means the repository has none."
  @spec put_readme(Item.t(), String.t() | nil, DateTime.t()) :: {:ok, Item.t()}
  def put_readme(%Item{} = item, readme, %DateTime{} = now)
      when is_binary(readme) or is_nil(readme) do
    item =
      item
      |> Ecto.Changeset.change(readme: readme, readme_fetched_at: DateTime.truncate(now, :second))
      |> Repo.update!()

    broadcast_project(item.id)
    {:ok, item}
  end

  @doc "Deprecated by hand, or archived on GitHub."
  @spec deprecated?(Item.t()) :: boolean()
  def deprecated?(%Item{deprecated_at: %DateTime{}}), do: true
  def deprecated?(%Item{attributes: %{"archived" => true}}), do: true
  def deprecated?(%Item{}), do: false

  @doc "Whether GitHub reports the project as archived (deprecated regardless of the manual mark)."
  @spec archived?(Item.t()) :: boolean()
  def archived?(%Item{attributes: attributes}), do: attributes["archived"] == true

  @doc "Marks the project deprecated by hand, with an optional reason."
  @spec deprecate(Item.t(), String.t() | nil, DateTime.t()) :: {:ok, Item.t()}
  def deprecate(%Item{} = item, reason, now \\ DateTime.utc_now()) do
    reason = if is_binary(reason), do: String.trim(reason)

    item
    |> Ecto.Changeset.change(
      deprecated_at: DateTime.truncate(now, :second),
      deprecation_reason: if(reason in [nil, ""], do: nil, else: String.slice(reason, 0, 1000))
    )
    |> update_project()
  end

  @doc "Clears the manual deprecation; an archived GitHub project stays deprecated."
  @spec undeprecate(Item.t()) :: {:ok, Item.t()}
  def undeprecate(%Item{} = item) do
    item
    |> Ecto.Changeset.change(deprecated_at: nil, deprecation_reason: nil)
    |> update_project()
  end

  @doc "A changeset for the project's instruction (our own Markdown introduction)."
  @spec change_instruction(Item.t(), map()) :: Ecto.Changeset.t()
  def change_instruction(%Item{} = item, attrs \\ %{}) do
    item
    |> Ecto.Changeset.cast(attrs, [:instruction], empty_values: [])
    |> Ecto.Changeset.update_change(:instruction, &blank_to_nil/1)
    |> Ecto.Changeset.validate_length(:instruction, max: @instruction_max_length)
  end

  @doc "Saves the instruction; blank text clears it."
  @spec update_instruction(Item.t(), map()) :: {:ok, Item.t()} | {:error, Ecto.Changeset.t()}
  def update_instruction(%Item{} = item, attrs) do
    item |> change_instruction(attrs) |> update_project()
  end

  defp update_project(changeset) do
    result =
      Repo.transact(fn ->
        lock_item!(changeset.data.id)

        with {:ok, item} <- Repo.update(changeset) do
          if item.instruction || item.deprecated_at do
            keep!([item.id], nil, DateTime.truncate(DateTime.utc_now(), :second))
            {:ok, %{item | removal_due_at: nil}}
          else
            {:ok, item}
          end
        end
      end)

    if match?({:ok, _}, result), do: broadcast_project(changeset.data.id)
    result
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(text) do
    if String.trim(text) == "", do: nil, else: text
  end

  @doc "Records why the last details fetch failed."
  @spec put_details_error(Item.t(), String.t()) :: {:ok, Item.t()}
  def put_details_error(%Item{} = item, message) when is_binary(message) do
    item = item |> Ecto.Changeset.change(details_error: message) |> Repo.update!()
    broadcast_project(item.id)
    {:ok, item}
  end

  defp observation_sinces(item_id) do
    Observation
    |> where([o], o.item_id == ^item_id)
    |> select([o], fragment("?->>'since'", o.attributes))
    |> distinct(true)
    |> Repo.all()
    |> Enum.reject(&is_nil/1)
  end

  # Only automatic rows are added or removed; a manual label with the same name is kept.
  defp sync_auto_labels!(item_id, names, now) do
    existing = Label |> where(item_id: ^item_id) |> Repo.all()

    stale_ids =
      for %Label{origin: "auto", name: name, id: id} <- existing, name not in names, do: id

    Label |> where([l], l.id in ^stale_ids) |> Repo.delete_all()

    taken = MapSet.new(existing, & &1.name)

    rows =
      for name <- names, not MapSet.member?(taken, name), do: auto_label_row(item_id, name, now)

    Repo.insert_all(Label, rows, on_conflict: :nothing, conflict_target: [:item_id, :name])
    :ok
  end

  defp auto_label_row(item_id, name, now),
    do: %{item_id: item_id, name: name, origin: "auto", inserted_at: now, updated_at: now}
end
