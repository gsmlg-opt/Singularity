defmodule Singularity.KnowledgeBookImportTest do
  use Singularity.DataCase, async: true
  use Styx.Testing, repo: Singularity.Repo

  alias Singularity.Knowledge
  alias Singularity.Knowledge.{BookFiles, BookImportWorker, BookMetadataWorker, Epub}
  alias Singularity.Test.FakeBookImportSSH

  @location "reader@books.example:/Calibre Library"

  test "imports nested EPUBs, counts duplicates and continues after an invalid file" do
    epub = epub_bytes()
    digest = Base.encode16(:crypto.hash(:sha256, epub), case: :lower)

    on_exit(fn ->
      File.rm(Path.join([Singularity.DataDir.root(), "published-books", digest <> ".epub"]))
    end)

    Process.put(FakeBookImportSSH, %{
      "/Calibre Library/A/invalid.epub" => "invalid bytes",
      "/Calibre Library/B/Book [1].epub" => epub,
      "/Calibre Library/C/Second copy.EPUB" => epub
    })

    assert {:ok, job} = Knowledge.queue_book_import(@location)
    assert {:ok, %{id: id}} = Knowledge.queue_book_import(@location)
    assert id == job.id
    assert :ok = BookImportWorker.perform(Repo.get!(Styx.Job, job.id))

    assert [
             %{
               meta: %{
                 "book_import" => %{
                   "imported" => 1,
                   "duplicates" => 1,
                   "failed" => 1,
                   "total" => 3
                 }
               }
             }
           ] =
             Knowledge.list_book_imports()

    assert {[%{title: "Book [1]"} = book], false} = Knowledge.list_books(1, 30)
    assert {:ok, path, "Book [1].epub"} = Knowledge.book_file(book)
    assert File.read!(path) == epub

    assert {:ok, %{"title" => "EPUB metadata", "author" => "Example author"}} =
             Epub.metadata(path)
  end

  test "checks the server allowlist and format before queueing" do
    assert {:error, :ssh_host_not_allowed} = Knowledge.queue_book_import("unknown:/books")

    assert {:error, :invalid_location} =
             Knowledge.queue_book_import("reader@books.example:relative")

    assert {:error, :invalid_location} = Knowledge.queue_book_import("-oProxyCommand:anywhere")
    refute_enqueued(worker: BookImportWorker)
  end

  @tag :tmp_dir
  test "the web limit is enforced independently of staged import", %{tmp_dir: tmp_dir} do
    assert Knowledge.book_upload_limit() == 1000 * 1024 * 1024
    path = Path.join(tmp_dir, "large.epub")
    {:ok, file} = :file.open(path, [:write, :binary])
    {:ok, _offset} = :file.position(file, Knowledge.book_upload_limit() + 1)
    :ok = :file.truncate(file)
    :ok = :file.close(file)

    assert {:error, :too_large} = BookFiles.prepare(path, "large.epub", :upload)
    assert {:error, :invalid_epub} = BookFiles.prepare(path, "large.epub", :staged)
  end

  @tag :tmp_dir
  test "re-import repairs a missing original and retries failed or interrupted extraction", %{
    tmp_dir: tmp_dir
  } do
    source = Path.join(tmp_dir, "copy.epub")
    File.write!(source, epub_bytes())
    assert {:ok, %{id: id} = book} = Knowledge.upload_book(source, "copy.epub")
    assert {:ok, original, _filename} = Knowledge.book_file(book)
    on_exit(fn -> File.rm(original) end)

    Repo.delete_all(Styx.Job)
    File.rm!(original)
    assert {:error, :enoent} = perform_job(BookMetadataWorker, %{item_id: id})
    assert Knowledge.get_book!(id).attributes["metadata_status"] == "failed"

    assert {:existing, %{id: ^id} = pending} = Knowledge.upload_book(source, "new.epub")
    assert pending.attributes["metadata_status"] == "pending"
    assert File.read!(source) == File.read!(original)
    assert_enqueued(worker: BookMetadataWorker, args: %{item_id: id})

    Repo.delete_all(Styx.Job)
    assert {:existing, %{id: ^id}} = Knowledge.upload_book(source, "new.epub")
    assert {:ok, _book} = Knowledge.retry_book_metadata(id)
    assert [_job] = all_enqueued(worker: BookMetadataWorker)
  end

  @tag :tmp_dir
  test "an aborted import leaves no staged bytes", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "input.epub")
    File.write!(path, epub_bytes())
    {:ok, file} = BookFiles.prepare(path, "input.epub", :upload)

    assert {:error, :aborted} =
             BookFiles.stage(path, file.digest, :upload, fn staged ->
               assert File.regular?(staged)
               {:error, :aborted}
             end)

    refute Enum.any?(BookFiles.candidates(), fn {digest, _, _} -> digest == file.digest end)
  end

  defp epub_bytes do
    {:ok, {_name, bytes}} =
      :zip.create(
        ~c"book.epub",
        [
          {~c"META-INF/container.xml",
           "<container><rootfile full-path=\"content.opf\"/></container>"},
          {~c"mimetype", "application/epub+zip"},
          {~c"content.opf",
           "<package data-test=\"#{System.unique_integer([:positive])}\"><metadata><dc:title>EPUB metadata</dc:title><dc:creator>Example author</dc:creator></metadata></package>"}
        ],
        [:memory, {:compress, :all}]
      )

    bytes
  end
end
