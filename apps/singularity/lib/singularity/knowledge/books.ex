defmodule Singularity.Knowledge.Books do
  @moduledoc false

  import Ecto.Query

  alias Singularity.{Knowledge, Repo}

  alias Singularity.Knowledge.{
    BookISBN,
    BookFiles,
    BookImportSSH,
    BookImportWorker,
    BookMetadataWorker,
    Item
  }

  @book "published_book"
  @book_version 2

  @doc "The maximum size in bytes of a book upload."
  defdelegate book_upload_limit(), to: BookFiles, as: :max_bytes

  @doc "Queues a book import from a configured SSH directory."
  def queue_book_import(location) do
    with {:ok, host, directory} <- BookImportSSH.parse(location) do
      Styx.insert(BookImportWorker.new(%{location: host <> ":" <> directory}))
    end
  end

  @doc "Recent SSH book imports and their progress."
  def list_book_imports do
    worker = Styx.Worker.to_string(BookImportWorker)

    Styx.Job
    |> where(worker: ^worker)
    |> order_by(desc: :id)
    |> limit(10)
    |> Repo.all()
  end

  @doc "Stores an uploaded book and queues the extraction of its book metadata."
  @spec upload_book(Path.t(), String.t(), DateTime.t()) ::
          {:ok, Item.t()} | {:existing, Item.t()} | {:error, term()}
  def upload_book(path, filename, now \\ DateTime.utc_now()) do
    save_book(path, filename, now, :upload)
  end

  @doc false
  def import_staged_book(path, filename) do
    save_book(path, filename, DateTime.utc_now(), :staged)
  end

  defp save_book(path, filename, now, mode) do
    now = DateTime.truncate(now, :second)

    with {:ok, file} <- BookFiles.prepare(path, filename, mode) do
      BookFiles.stage(path, file, mode, fn staged ->
        # Complete the expensive copy before taking the lock. Publish the original
        # only after every database write (including the job) has succeeded.
        Repo.transact(fn ->
          lock_digest(file.digest)

          with {:ok, result} <- insert_book(file, now),
               :ok <- BookFiles.publish(staged, file) do
            {:ok, result}
          end
        end)
        |> case do
          {:ok, outcome} -> outcome
          {:error, _reason} = error -> error
        end
      end)
    end
  end

  defp lock_digest(digest) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1::text, 7184))", [digest])
  end

  defp insert_book(file, now) do
    changeset =
      Item.changeset(%Item{}, %{
        kind: @book,
        external_id: file.digest,
        title: file.title,
        url: "urn:sha256:" <> file.digest,
        attributes: %{
          "filename" => file.filename,
          "format" => file.format,
          "metadata_status" => "pending"
        },
        first_seen_at: now,
        last_seen_at: now
      })

    case Repo.insert(changeset, on_conflict: :nothing, conflict_target: [:kind, :external_id]) do
      {:ok, %Item{id: nil}} ->
        book = Item |> lock("FOR UPDATE") |> Repo.get_by!(kind: @book, external_id: file.digest)

        if book.attributes["metadata_status"] == "ready" and
             book.attributes["book_version"] == @book_version do
          {:ok, {:existing, book}}
        else
          with {:ok, pending} <- requeue(book), do: {:ok, {:existing, pending}}
        end

      {:ok, item} ->
        Knowledge.record_manual_item!(item, now)

        with {:ok, _job} <- Styx.insert(BookMetadataWorker.new(%{item_id: item.id})) do
          {:ok, {:ok, item}}
        end

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc "Requeue a book, including one left pending by an interrupted worker."
  def retry_book_metadata(id), do: update_locked(id, &requeue/1)

  @doc "Re-extract books imported before spine and PDF source locations were introduced."
  def backfill_book_content do
    Item
    |> where(
      [i],
      i.kind == ^@book and
        fragment("COALESCE(?->>'book_version', '0') IN ('0', '1')", i.attributes)
    )
    |> select([i], i.id)
    |> Repo.all()
    |> Enum.reduce(%{queued: 0, failed: []}, fn id, counts ->
      case retry_book_metadata(id) do
        {:ok, _item} -> %{counts | queued: counts.queued + 1}
        {:error, _reason} -> %{counts | failed: [id | counts.failed]}
      end
    end)
  end

  defp requeue(book) do
    attributes = Map.put(book.attributes, "metadata_status", "pending")

    case Styx.insert(BookMetadataWorker.new(%{item_id: book.id})) do
      # A worker may already have written its result but still be executing.
      # Do not overwrite that result with pending when no new job was created.
      {:ok, %{conflict?: true}} -> {:ok, book}
      {:ok, _job} -> Repo.update(Ecto.Changeset.change(book, attributes: attributes))
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Reports unreferenced book files and missing originals. Cleanup is opt-in and
  limited to recognized orphans older than a day. Check again under the same
  digest lock used on upload before removing a file.
  """
  def reconcile_book_files(opts \\ []) do
    cleanup = Keyword.get(opts, :cleanup, false)
    cutoff = System.os_time(:second) - 86_400

    missing =
      Item
      |> where(kind: ^@book)
      |> select([i], {i.id, i.external_id, i.attributes})
      |> Repo.all()
      |> Enum.flat_map(fn {id, digest, attrs} ->
        if BookFiles.locate(digest, Map.get(attrs, "format", "epub")) == {:error, :enoent},
          do: [id],
          else: []
      end)

    files =
      for {digest, path, staged?} <- BookFiles.candidates(),
          {:ok, status} =
            Repo.transact(fn ->
              lock_digest(digest)

              cond do
                not staged? and
                    Repo.exists?(
                      from(i in Item, where: i.kind == ^@book and i.external_id == ^digest)
                    ) ->
                  {:ok, :keep}

                true ->
                  {:ok, BookFiles.orphan_status(path, cleanup, cutoff)}
              end
            end),
          status != :keep,
          do: {Path.basename(path), status}

    %{missing: Enum.sort(missing), orphans: Enum.sort(files)}
  end

  @doc "Lists published books by addition time and indicates whether another page exists."
  @spec list_books(pos_integer(), pos_integer()) :: {[Item.t()], boolean()}
  def list_books(page, per_page), do: list_books(page, per_page, "")

  def list_books(page, per_page, query) do
    items =
      Item
      |> where(kind: ^@book)
      |> filter_books(query)
      |> select([i], struct(i, [:id, :kind, :external_id, :title, :first_seen_at]))
      |> select_merge([i], %{attributes: fragment("? - 'content_locations'::text", i.attributes)})
      |> order_by(desc: :first_seen_at, desc: :id)
      |> limit(^(per_page + 1))
      |> offset(^((page - 1) * per_page))
      |> Repo.all()

    {results, remaining} = Enum.split(items, per_page)
    {results, remaining != []}
  end

  defp filter_books(query, ""), do: query

  defp filter_books(query, input) do
    pattern = "%" <> String.replace(input, ~r/[\\%_]/, "\\\\\\0") <> "%"
    isbn = BookISBN.normalize(input) || ""

    where(
      query,
      [i],
      ilike(i.title, ^pattern) or
        ilike(fragment("?->>'author'", i.attributes), ^pattern) or
        fragment("?->>'isbn' = ?", i.attributes, ^isbn)
    )
  end

  @doc "Returns the published book by id."
  def get_book(id), do: Item |> where(kind: ^@book) |> Repo.get(book_id(id))
  def get_book!(id), do: Item |> where(kind: ^@book) |> Repo.get!(book_id(id))

  @doc "Retrieves the stored file and download filename for a published book."
  def book_file(%Item{
        kind: @book,
        external_id: digest,
        attributes: %{"filename" => filename} = attrs
      }) do
    with {:ok, path} <- BookFiles.locate(digest, Map.get(attrs, "format", "epub")),
         do: {:ok, path, filename}
  end

  def book_file(nil), do: {:error, :enoent}

  def book_cover(%Item{kind: @book, external_id: digest, attributes: %{"cover" => format}})
      when format in ["jpg", "png"] do
    with {:ok, path} <- BookFiles.locate(digest, format),
         do: {:ok, path, if(format == "jpg", do: "image/jpeg", else: "image/png")}
  end

  def book_cover(_book), do: {:error, :enoent}

  @doc "Subscribes to updates to this title's extracted metadata."
  def subscribe_book(id),
    do: Phoenix.PubSub.subscribe(Singularity.PubSub, book_topic(book_id(id)))

  def edit_book(id, %{"title" => title, "author" => author, "isbn" => input})
      when is_binary(title) and is_binary(author) and is_binary(input) do
    title = BookFiles.clean_text(title, 512)
    author = BookFiles.clean_text(author, 512)
    isbn = BookISBN.normalize(input)

    cond do
      title == "" ->
        {:error, :invalid_title}

      String.trim(input) != "" and is_nil(isbn) ->
        {:error, :invalid_isbn}

      true ->
        update_locked(id, fn book ->
          fields = %{"title" => title, "author" => blank_to_nil(author), "isbn" => isbn}
          previous = Map.put(book.attributes, "title", book.title)
          changed = for {key, value} <- fields, previous[key] != value, do: key
          manual = Enum.uniq(changed ++ Map.get(book.attributes, "manual_fields", []))

          attributes =
            book.attributes
            |> Map.merge(Map.drop(fields, ["title"]))
            |> Map.put("manual_fields", manual)

          Repo.update(Ecto.Changeset.change(book, title: title, attributes: attributes))
        end)
    end
  end

  def edit_book(_id, _attrs), do: {:error, :invalid_title}

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  @doc false
  def update_book_metadata(%Item{kind: @book, id: id}, status, fields \\ %{}) do
    update_locked(id, fn book ->
      # Read edits made while extraction was running before applying automatic fields.
      manual = Map.get(book.attributes, "manual_fields", [])
      automatic = fields |> Map.take(["title", "author", "isbn"]) |> Map.drop(manual)

      attributes =
        book.attributes
        |> Map.merge(Map.drop(automatic, ["title"]))
        |> Map.put("metadata_status", status)

      changes = %{attributes: attributes, title: Map.get(automatic, "title", book.title)}

      if status == "ready" do
        with {:ok, attributes} <- save_cover(book, attributes, fields["cover_bytes"]) do
          attributes =
            attributes
            |> Map.put("book_version", @book_version)
            |> Map.put("content_locations", Map.get(fields, "content_locations", []))

          changes =
            changes
            |> Map.put(:attributes, attributes)
            |> put_content(book, Map.get(fields, "content", book.content))

          Repo.update(Ecto.Changeset.change(book, changes))
        end
      else
        Repo.update(Ecto.Changeset.change(book, changes))
      end
    end)
  end

  defp put_content(changes, %{content: content}, content), do: changes

  defp put_content(changes, _book, content) do
    Map.merge(changes, %{
      content: content,
      content_updated_at: DateTime.truncate(DateTime.utc_now(), :second)
    })
  end

  defp save_cover(book, attributes, bytes) do
    case BookFiles.save_cover(book.external_id, bytes) do
      {:ok, format} ->
        sha256 = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
        {:ok, Map.merge(attributes, %{"cover" => format, "cover_sha256" => sha256})}

      :none ->
        {:ok, attributes}

      {:error, _reason} = error ->
        error
    end
  end

  defp update_locked(id, callback) do
    Repo.transact(fn ->
      case Item |> where(kind: ^@book) |> lock("FOR UPDATE") |> Repo.get(book_id(id)) do
        nil -> {:error, :book_not_found}
        book -> callback.(book)
      end
    end)
    |> broadcast()
  end

  defp broadcast({:ok, book} = result) do
    Phoenix.PubSub.broadcast(Singularity.PubSub, book_topic(book.id), {:book_updated, book})
    result
  end

  defp broadcast({:error, _reason} = result), do: result

  defp book_topic(id), do: "knowledge:published_book:#{id}"

  defp book_id(id) when is_integer(id) and id in 1..9_223_372_036_854_775_807, do: id

  defp book_id(value) when is_binary(value) and byte_size(value) <= 19 do
    case Integer.parse(value) do
      {id, ""} -> book_id(id)
      _invalid -> 0
    end
  end

  defp book_id(_value), do: 0
end
