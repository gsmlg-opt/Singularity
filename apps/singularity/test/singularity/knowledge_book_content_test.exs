defmodule Singularity.KnowledgeBookContentTest do
  use Singularity.DataCase, async: false
  use Styx.Testing, repo: Singularity.Repo

  alias Singularity.{DataDir, Knowledge}
  alias Singularity.Knowledge.{BookISBN, BookMetadataWorker, BookPDF, Epub}

  @fixture Path.expand("../fixtures/documents/sample.pdf", __DIR__)
  @cover Base.decode64!(
           "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="
         )

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    previous = DataDir.root()
    Application.put_env(:singularity, :data_dir, tmp_dir)
    on_exit(fn -> Application.put_env(:singularity, :data_dir, previous) end)
    :ok
  end

  test "validates ISBN checksums and recognizes hyphenated identifiers" do
    assert BookISBN.normalize("urn:isbn:978-0-306-40615-7") == "9780306406157"
    assert BookISBN.normalize("0-8044-2957-x") == "080442957X"
    assert BookISBN.find("Book ISBN-10: 0 306 40615 2") == "0306406152"
    refute BookISBN.normalize("9780306406151")
    refute BookISBN.normalize("030640615X")
    refute BookISBN.normalize("1234567890128")
  end

  test "extracts an EPUB in spine order with a relative OPF cover and searchable text", %{
    tmp_dir: dir
  } do
    path = epub(dir)
    assert {:ok, book} = Knowledge.upload_book(path, "Reader.epub")
    assert :ok = perform_job(BookMetadataWorker, %{item_id: book.id})
    stored = Knowledge.get_book!(book.id)
    assert stored.title == "Spine demo"
    assert stored.content == "First paragraph\n\nSecond paragraph"
    assert stored.attributes["isbn"] == "9780306406157"
    assert stored.attributes["author"] == "J. Doe"
    assert {:ok, path, "image/png"} = Knowledge.book_cover(stored)
    assert File.read!(path) == @cover
    assert {[%{id: id}], false} = Knowledge.search_items("first paragraph", 1, 30)
    assert id == book.id

    for query <- ["978-0-306-40615-7", "J. Doe", "spine"] do
      assert {[%{id: ^id, content: nil}], false} = Knowledge.list_books(1, 30, query)
    end

    assert %{missing: [], orphans: []} = Knowledge.reconcile_book_files()
  end

  test "invalid spine contents fail without publishing partial text", %{tmp_dir: dir} do
    assert {:error, :invalid_epub_chapter} = Epub.extract(epub(dir, "missing.xhtml"))
  end

  test "an edit concurrent with extraction wins and the old archive can be backfilled", %{
    tmp_dir: dir
  } do
    assert {:ok, book} = Knowledge.upload_book(epub(dir), "Reader.epub")
    Repo.delete_all(Styx.Job)
    assert %{queued: 1, failed: []} = Knowledge.backfill_book_content()
    assert_enqueued(worker: BookMetadataWorker, args: %{item_id: book.id})

    attrs = %{"title" => "My edition", "author" => "Editor", "isbn" => "0306406152"}
    assert {:error, :invalid_isbn} = Knowledge.edit_book(book.id, %{attrs | "isbn" => "01"})
    assert {:error, :invalid_title} = Knowledge.edit_book(book.id, %{attrs | "title" => " "})
    assert {:ok, _} = Knowledge.edit_book(book.id, attrs)
    assert :ok = perform_job(BookMetadataWorker, %{item_id: book.id})
    stored = Knowledge.get_book!(book.id)
    assert stored.title == "My edition"
    assert stored.attributes["isbn"] == "0306406152"
    assert stored.attributes["author"] == "Editor"
    assert stored.content =~ "First paragraph"
    assert %{queued: 0, failed: []} = Knowledge.backfill_book_content()
  end

  test "PDF text comes through Documents and optionally has a first-page thumbnail", %{
    tmp_dir: dir
  } do
    previous = Application.fetch_env!(:singularity, :document_extractor)
    on_exit(fn -> Application.put_env(:singularity, :document_extractor, previous) end)
    Application.put_env(:singularity, :document_extractor, Singularity.Documents.XbergExtractor)
    fake = Path.join(dir, "invalid.pdf")
    File.write!(fake, "not a PDF")
    assert {:error, :invalid_pdf} = BookPDF.validate(fake)
    assert {:error, :invalid_pdf} = Knowledge.upload_book(fake, "rejected.pdf")
    assert {:ok, book} = Knowledge.upload_book(@fixture, "Report.PDF")
    assert :ok = perform_job(BookMetadataWorker, %{item_id: book.id})
    stored = Knowledge.get_book!(book.id)
    assert stored.attributes["format"] == "pdf"
    assert stored.title == "Sample PDF"
    assert stored.content =~ "Singularity sample document"
    assert {:ok, path, "Report.pdf"} = Knowledge.book_file(stored)
    assert File.read!(path) == File.read!(@fixture)

    if System.find_executable("pdftoppm") do
      assert {:ok, cover, "image/jpeg"} = Knowledge.book_cover(stored)
      assert <<255, 216, 255, _::binary>> = File.read!(cover)
    end
  end

  defp epub(dir, chapter \\ "first%20part.xhtml") do
    package = """
    <package>
      <metadata>
        <dc:title>Spine demo</dc:title><dc:creator>J. Doe</dc:creator>
        <dc:identifier>urn:isbn:978-0-306-40615-7</dc:identifier>
      </metadata>
      <manifest>
        <item id="cover" href="../img.png" properties="cover-image"/>
        <item id="two" href="two.xhtml" media-type="application/xhtml+xml"/>
        <item id="one" href="#{chapter}" media-type="application/xhtml+xml"/>
      </manifest>
      <spine><itemref idref="one"/><itemref idref="two"/></spine>
    </package>
    """

    path = Path.join(dir, "input.epub")

    {:ok, _} =
      :zip.create(
        String.to_charlist(path),
        [
          {~c"mimetype", "application/epub+zip"},
          {~c"META-INF/container.xml",
           ~s(<container><rootfile full-path="OPS/book.opf"/></container>)},
          {~c"OPS/book.opf", package},
          {~c"OPS/two.xhtml", "<html><body><p>Second paragraph</p></body></html>"},
          {~c"OPS/first part.xhtml", "<head><title>Skip</title></head><p>First paragraph</p>"},
          {~c"img.png", @cover}
        ],
        [{:compress, :all}]
      )

    path
  end
end
