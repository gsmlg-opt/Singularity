defmodule Singularity.Knowledge.Books do
  @moduledoc false

  import Ecto.Query

  alias Singularity.{Knowledge, Repo}

  alias Singularity.Knowledge.{
    BookFiles,
    BookImportSSH,
    BookImportWorker,
    BookMetadataWorker,
    Item
  }

  @book "published_book"

  @doc "The maximum size in bytes of an EPUB upload."
  defdelegate book_upload_limit(), to: BookFiles, as: :max_bytes

  @doc "Queues an EPUB import from a configured SSH directory."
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

  @doc "Stores an uploaded EPUB and queues the extraction of its book metadata."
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
      BookFiles.stage(path, file.digest, mode, fn staged ->
        # Complete the expensive copy before taking the lock. Publish the original
        # only after every database write (including the job) has succeeded.
        Repo.transact(fn ->
          lock_digest(file.digest)

          with {:ok, result} <- insert_book(file, now),
               :ok <- BookFiles.publish(staged, file.digest) do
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
        attributes: %{"filename" => file.filename, "metadata_status" => "pending"},
        first_seen_at: now,
        last_seen_at: now
      })

    case Repo.insert(changeset, on_conflict: :nothing, conflict_target: [:kind, :external_id]) do
      {:ok, %Item{id: nil}} ->
        book = Item |> lock("FOR UPDATE") |> Repo.get_by!(kind: @book, external_id: file.digest)

        if book.attributes["metadata_status"] == "ready" do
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
  def retry_book_metadata(id) do
    Repo.transact(fn ->
      case Item |> where(kind: ^@book) |> lock("FOR UPDATE") |> Repo.get(book_id(id)) do
        nil -> {:error, :book_not_found}
        book -> requeue(book)
      end
    end)
    |> broadcast()
  end

  defp requeue(book) do
    attributes = Map.put(book.attributes, "metadata_status", "pending")

    with {:ok, _job} <- Styx.insert(BookMetadataWorker.new(%{item_id: book.id})) do
      Repo.update(Ecto.Changeset.change(book, attributes: attributes))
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
      |> select([i], {i.id, i.external_id})
      |> Repo.all()
      |> Enum.flat_map(fn {id, digest} ->
        if BookFiles.locate(digest) == {:error, :enoent}, do: [id], else: []
      end)

    files =
      for {digest, path, staged?} <- BookFiles.candidates(),
          {:ok, status} =
            Repo.transact(fn ->
              lock_digest(digest)

              cond do
                not staged? and
                    Repo.exists?(
                      from i in Item, where: i.kind == ^@book and i.external_id == ^digest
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
  def list_books(page, per_page) do
    items =
      Item
      |> where(kind: ^@book)
      |> order_by(desc: :first_seen_at, desc: :id)
      |> limit(^(per_page + 1))
      |> offset(^((page - 1) * per_page))
      |> Repo.all()

    {results, remaining} = Enum.split(items, per_page)
    {results, remaining != []}
  end

  @doc "Returns the published book by id."
  def get_book(id), do: Item |> where(kind: ^@book) |> Repo.get(book_id(id))
  def get_book!(id), do: Item |> where(kind: ^@book) |> Repo.get!(book_id(id))

  @doc "Retrieves the stored file and download filename for a published book."
  def book_file(%Item{kind: @book, external_id: digest, attributes: %{"filename" => filename}}) do
    with {:ok, path} <- BookFiles.locate(digest), do: {:ok, path, filename}
  end

  def book_file(nil), do: {:error, :enoent}

  @doc "Subscribes to updates to this title's extracted metadata."
  def subscribe_book(id),
    do: Phoenix.PubSub.subscribe(Singularity.PubSub, book_topic(book_id(id)))

  @doc false
  def update_book_metadata(%Item{kind: @book} = book, status, fields \\ %{}) do
    attributes =
      book.attributes
      |> Map.merge(Map.drop(fields, ["title"]))
      |> Map.put("metadata_status", status)

    title = Map.get(fields, "title", book.title)

    book
    |> Ecto.Changeset.change(title: title, attributes: attributes)
    |> Repo.update()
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
