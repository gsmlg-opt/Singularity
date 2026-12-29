defmodule Singularity.Knowledge.Library do
  @moduledoc """
  Personal documents and articles share the knowledge table. Only documents
  have immutable local originals. A bookmark and feed entry for the same URL
  share the article, its text and distinct source memberships.
  """

  import Ecto.Query

  alias Singularity.{DataDir, Documents, Knowledge, Repo}
  alias Singularity.Knowledge.{Item, LibraryWorker, WebContent}

  @types %{
    ".txt" => "text/plain",
    ".md" => "text/markdown",
    ".pdf" => "application/pdf",
    ".html" => "text/html",
    ".rtf" => "application/rtf",
    ".docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    ".xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    ".pptx" => "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    ".odt" => "application/vnd.oasis.opendocument.text"
  }
  @upload_limit 50 * 1024 * 1024
  @content_limit 8 * 1024 * 1024
  @page_size 30

  def document_upload_limit, do: @upload_limit
  def document_extensions, do: @types |> Map.keys() |> Enum.sort()

  def library_items(page) when page in 1..2_147_483_647 do
    {rows, extra} =
      query()
      |> order_by(desc: :first_seen_at, desc: :id)
      |> select([i], struct(i, [:id, :kind, :title, :url, :summary, :first_seen_at]))
      |> select_merge([i], %{attributes: fragment("? - 'content_locations'::text", i.attributes)})
      |> limit(^(@page_size + 1))
      |> offset(^((page - 1) * @page_size))
      |> Repo.all()
      |> Enum.split(@page_size)

    {rows, extra != []}
  end

  def library_item!(id), do: Repo.get!(query(), parse_id(id))

  def subscribe_library_item(id),
    do: Phoenix.PubSub.subscribe(Singularity.PubSub, topic(parse_id(id)))

  defp topic(id), do: "knowledge:library:#{id}"
  defp query, do: where(Item, [i], i.kind in ["article", "document"])

  defp parse_id(id) when is_integer(id) and id in 1..9_223_372_036_854_775_807, do: id

  defp parse_id(id) when is_binary(id) and byte_size(id) <= 19 do
    case Integer.parse(id) do
      {number, ""} -> parse_id(number)
      _ -> 0
    end
  end

  defp parse_id(_id), do: 0

  def download_document(id) do
    case Item |> where(kind: "document") |> Repo.get(parse_id(id)) do
      nil -> {:error, :enoent}
      item -> locate(item)
    end
  end

  defp locate(%Item{external_id: digest, attributes: %{"filename" => name}}) do
    with true <- Regex.match?(~r/\A[a-f0-9]{64}\z/, digest),
         path = Path.join([DataDir.root(), "documents", digest]),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(path) do
      {:ok, path, name}
    else
      _ -> {:error, :enoent}
    end
  end

  def upload_document(path, filename) do
    name =
      filename |> String.replace("\\", "/") |> Path.basename() |> String.replace(~r/\p{Cc}/u, "")

    extension = name |> Path.extname() |> String.downcase()

    with true <- Map.has_key?(@types, extension),
         {:ok, %File.Stat{type: :regular, size: size}} when size in 1..@upload_limit <-
           File.lstat(path) do
      title = name |> Path.rootname() |> String.trim() |> String.slice(0, 160)
      directory = DataDir.path!("documents")
      staged = Path.join(directory, Base.url_encode64(:crypto.strong_rand_bytes(18)) <> ".part")

      try do
        with :ok <- File.cp(path, staged) do
          digest =
            staged
            |> File.stream!(65_536)
            |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
            |> :crypto.hash_final()
            |> Base.encode16(case: :lower)

          title = if title == "", do: digest, else: title

          save(
            %{
              kind: "document",
              external_id: digest,
              title: title,
              url: "urn:sha256:" <> digest,
              attributes: %{
                "filename" => title <> extension,
                "mime_type" => @types[extension],
                "extraction_status" => "pending"
              }
            },
            fn -> File.rename(staged, Path.join(directory, digest)) end
          )
        end
      after
        File.rm(staged)
      end
    else
      false -> {:error, :unsupported_format}
      {:ok, %{size: size}} when size > @upload_limit -> {:error, :too_large}
      _ -> {:error, :invalid_document}
    end
  rescue
    error in File.Error -> {:error, error.reason}
  end

  def bookmark(url) do
    with {:ok, url} <- WebContent.normalize(url) do
      status = if WebContent.allowed?(url), do: "pending", else: "link_only"

      save(
        %{
          kind: "article",
          external_id: WebContent.key(url),
          title: url,
          url: url,
          attributes: %{"extraction_status" => status}
        },
        fn -> :ok end
      )
    end
  end

  # A duplicate still records that the user wants to keep the item. The
  # upload is published after the writes so queue failures leave no original.
  defp save(attrs, publish) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    changeset =
      Item.changeset(%Item{}, Map.merge(attrs, %{first_seen_at: now, last_seen_at: now}))

    Repo.transact(fn ->
      with {:ok, inserted} <-
             Repo.insert(changeset, on_conflict: :nothing, conflict_target: [:kind, :external_id]) do
        item =
          if inserted.id do
            inserted
          else
            Item
            |> lock("FOR UPDATE")
            |> Repo.get_by!(kind: attrs.kind, external_id: attrs.external_id)
          end

        Knowledge.record_manual_item!(item, now)

        with {:ok, item} <- maybe_queue(item),
             :ok <- publish.() do
          {:ok, item}
        end
      end
    end)
  end

  @doc "Queue article text inside the same transaction as a feed observation."
  def enqueue_article!(%Item{kind: "article"} = item, _now) do
    {:ok, _item} = maybe_queue(item)
    :ok
  end

  defp maybe_queue(item) do
    cond do
      item.attributes["extraction_status"] == "ready" -> {:ok, item}
      item.kind == "article" and not WebContent.allowed?(item.url) -> {:ok, item}
      true -> queue(item)
    end
  end

  @doc "Queue previously extracted PDF documents that predate physical page locations."
  def backfill_pdf_locations do
    missing =
      from(i in Item,
        where:
          i.kind == "document" and fragment("?->>'mime_type' = 'application/pdf'", i.attributes),
        where: is_nil(fragment("?->'content_locations'", i.attributes))
      )

    missing
    |> select([i], i.id)
    |> Repo.all()
    |> Enum.reduce(%{queued: 0, failed: []}, fn id, counts ->
      # Recheck after locking in case extraction completed during the batch.
      result =
        Repo.transact(fn ->
          case missing |> lock("FOR UPDATE") |> Repo.get(id) do
            nil -> {:ok, :skipped}
            item -> queue(item, :backfill)
          end
        end)

      case result do
        {:ok, :skipped} -> counts
        {:ok, _item} -> %{counts | queued: counts.queued + 1}
        {:error, _reason} -> %{counts | failed: [id | counts.failed]}
      end
    end)
  end

  def refresh_library_item(id) do
    Repo.transact(fn ->
      case query() |> lock("FOR UPDATE") |> Repo.get(parse_id(id)) do
        nil -> {:error, :not_found}
        item -> queue(item)
      end
    end)
  end

  defp queue(item, mode \\ :refresh) do
    if item.kind == "article" and not WebContent.allowed?(item.url) do
      {:error, :host_not_allowed}
    else
      queue = if item.kind == "article", do: :web_content, else: :default

      case Styx.insert(LibraryWorker.new(%{item_id: item.id}, queue: queue)) do
        {:ok, %{conflict?: true}} when mode == :backfill -> {:ok, :skipped}
        {:ok, _job} -> update_item(item, "pending", %{})
        {:error, _reason} = error -> error
      end
    end
  end

  @doc false
  def extract(id, final?) do
    case Repo.get(query(), parse_id(id)) do
      nil ->
        {:cancel, :not_found}

      item ->
        case extracted_fields(item) do
          {:ok, fields} ->
            store(item, "ready", fields)

          {:error, reason} ->
            if final?, do: store(item, "failed", %{})
            {:error, reason}
        end
    end
  end

  defp extracted_fields(item) do
    with {:ok, %{content: text, title: title} = result} <- extract_item(item) do
      cond do
        not is_binary(text) or byte_size(text) > @content_limit ->
          {:error, :content_too_large}

        not String.valid?(text) ->
          {:error, :invalid_text}

        true ->
          text = text |> String.replace(<<0>>, "") |> String.trim()
          title = (title || "") |> String.replace(<<0>>, "") |> String.trim()
          title = if title == "", do: item.title, else: String.slice(title, 0, 512)

          if text == "" do
            {:error, :empty_document}
          else
            updated =
              if text == item.content,
                do: item.content_updated_at,
                else: DateTime.utc_now() |> DateTime.truncate(:second)

            fields = %{title: title, content: text, content_updated_at: updated}

            if item.kind == "document" and item.attributes["mime_type"] == "application/pdf" do
              attrs =
                Map.put(
                  item.attributes,
                  "content_locations",
                  Map.get(result, :content_locations, [])
                )

              {:ok, Map.put(fields, :attributes, attrs)}
            else
              {:ok, fields}
            end
          end
      end
    end
  end

  defp extract_item(%Item{kind: "article"} = item), do: WebContent.extract(item.url)

  defp extract_item(%Item{kind: "document"} = item) do
    with {:ok, path, _} <- locate(item),
         {:ok, result} <- Documents.extract(path, mime_type: item.attributes["mime_type"]) do
      {:ok, Map.take(result, [:title, :content, :content_locations])}
    end
  end

  defp store(item, status, fields) do
    case update_item(item, status, fields) do
      {:ok, _updated} ->
        Phoenix.PubSub.broadcast(Singularity.PubSub, topic(item.id), {:library_updated, item.id})
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp update_item(item, status, fields) do
    attrs =
      fields |> Map.get(:attributes, item.attributes) |> Map.put("extraction_status", status)

    item |> Ecto.Changeset.change(Map.put(fields, :attributes, attrs)) |> Repo.update(log: false)
  end
end
