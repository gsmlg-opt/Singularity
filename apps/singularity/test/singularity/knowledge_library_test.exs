defmodule Singularity.Knowledge.LibraryTest do
  use Singularity.DataCase, async: true
  use Styx.Testing, repo: Singularity.Repo

  alias Singularity.{DataDir, Knowledge}
  alias Singularity.Knowledge.{LibraryWorker, WebContent}

  @tag :tmp_dir
  test "imports and deduplicates documents, extracts and recovers a missing original", %{
    tmp_dir: tmp
  } do
    bytes = "Library document #{System.unique_integer([:positive])}"
    path = Path.join(tmp, "test")
    File.write!(path, bytes)
    digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    original = Path.join([DataDir.root(), "documents", digest])
    on_exit(fn -> File.rm(original) end)

    assert {:ok, item} = Knowledge.upload_document(path, "../Example.md")
    assert item.title == "Example"
    assert item.external_id == digest
    assert {:ok, ^original, "Example.md"} = Knowledge.download_document(item.id)
    assert File.read!(original) == bytes
    assert_enqueued(worker: LibraryWorker, queue: :default, args: %{item_id: item.id})
    assert :ok = perform_job(LibraryWorker, %{item_id: item.id})
    assert_received {:fake_extractor_called, ^original, [mime_type: "text/markdown"]}
    assert Knowledge.library_item!(item.id).content == "# Fake"
    assert Knowledge.library_item!(item.id).attributes["extraction_status"] == "ready"

    File.rm!(original)
    assert {:error, :enoent} = Knowledge.download_document(item.id)

    assert {:error, :enoent} =
             perform_job(LibraryWorker, %{item_id: item.id}, attempt: 3, max_attempts: 3)

    assert Knowledge.library_item!(item.id).attributes["extraction_status"] == "failed"
    assert Knowledge.library_item!(item.id).content == "# Fake"
    assert {:ok, existing} = Knowledge.upload_document(path, "Duplicate.md")
    assert existing.id == item.id
    assert File.read!(original) == bytes
    assert existing.attributes["extraction_status"] == "pending"
    assert length(Knowledge.list_item_sources(item.id)) == 1
    assert {[_one], false} = Knowledge.library_items(1)
  end

  test "the production extractor reads extensionless Markdown and PDF originals by MIME type" do
    for {name, expected} <- [
          {"sample.md", "Singularity Notes"},
          {"sample.pdf", "Singularity sample document"}
        ] do
      fixture = Path.expand("../fixtures/documents/" <> name, __DIR__)
      assert {:ok, item} = Knowledge.upload_document(fixture, name)
      assert {:ok, original, ^name} = Knowledge.download_document(item.id)
      on_exit(fn -> File.rm(original) end)
      assert Path.extname(original) == ""

      assert {:ok, result} =
               Singularity.Documents.XbergExtractor.extract(original,
                 mime_type: item.attributes["mime_type"]
               )

      assert result.content =~ expected
    end
  end

  @tag :tmp_dir
  test "rejects invalid documents and oversized files before import", %{tmp_dir: tmp} do
    path = Path.join(tmp, "file")
    File.write!(path, "")
    assert {:error, :invalid_document} = Knowledge.upload_document(path, "Empty.txt")
    assert {:error, :unsupported_format} = Knowledge.upload_document(path, "File.exe")
    {:ok, file} = :file.open(path, [:write, :binary])
    {:ok, _} = :file.position(file, Knowledge.document_upload_limit() + 1)
    :ok = :file.truncate(file)
    :ok = :file.close(file)
    assert {:error, :too_large} = Knowledge.upload_document(path, "Huge.pdf")
    assert {[], false} = Knowledge.library_items(1)
    refute_enqueued(worker: LibraryWorker)
  end

  test "failed page refresh preserves the last article and can be retried" do
    HTTP.Test.verify_on_exit!()
    assert {:ok, item} = Knowledge.bookmark("https://news.example.org/post")

    HTTP.Test.expect(WebContent, fn _ ->
      HTTP.Test.html("<article><p>First capture.</p></article>")
    end)

    assert :ok = perform_job(LibraryWorker, %{item_id: item.id})
    assert Knowledge.library_item!(item.id).title == item.url
    HTTP.Test.expect(WebContent, fn _ -> HTTP.Test.status(503) end)

    assert {:error, {:http_status, 503}} =
             perform_job(LibraryWorker, %{item_id: item.id}, attempt: 3, max_attempts: 3)

    assert Knowledge.library_item!(item.id).content == "First capture."

    assert {:ok, %{attributes: %{"extraction_status" => "pending"}}} =
             Knowledge.refresh_library_item(item.id)
  end
end
