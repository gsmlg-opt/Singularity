defmodule SingularityWeb.LibraryLiveTest do
  use SingularityWeb.ConnCase, async: true
  use Styx.Testing, repo: Singularity.Repo

  import Phoenix.LiveViewTest
  alias Singularity.Knowledge.LibraryWorker

  test "bookmarks are visible in the library with confirmation on external links", %{conn: conn} do
    {:ok, manual, _} = live(conn, "/source/manual")

    {:ok, view, _} =
      manual
      |> element("#add-bookmark")
      |> render_click()
      |> follow_redirect(conn, "/source/manual/bookmarks/new")

    view |> form("#bookmark-form", url: "file:///example") |> render_submit()
    assert has_element?(view, "#library-form-error")
    view |> form("#bookmark-form", url: "https://docs.example.org/guide") |> render_submit()
    {path, _} = assert_redirect(view)
    {:ok, detail, _} = live(conn, path)
    assert has_element?(detail, "#library-status", "Link saved")
    assert has_element?(detail, "a[href^='/out?']", "https://docs.example.org/guide")
    assert has_element?(detail, "#library-sources", "Added manually")
    assert response(get(conn, path <> "/download"), 404)
    {:ok, library, _} = live(conn, "/knowledge/library")
    assert has_element?(library, "#library-items a[href='#{path}']")
  end

  test "document upload, background extraction, search and original download", %{conn: conn} do
    {:ok, manual, _} = live(conn, "/source/manual")

    {:ok, view, _} =
      manual
      |> element("#add-document")
      |> render_click()
      |> follow_redirect(conn, "/source/manual/documents/new")

    bytes = "Live upload #{System.unique_integer([:positive])}"
    digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    on_exit(fn -> File.rm(Path.join([Singularity.DataDir.root(), "documents", digest])) end)

    view
    |> file_input("#document-form", :document, [
      %{name: "Notes.txt", content: bytes, type: "text/plain"}
    ])
    |> render_upload("Notes.txt")

    view |> form("#document-form") |> render_submit()
    {path, _} = assert_redirect(view)
    assert "/knowledge/library/" <> id = path

    {:ok, detail, _} = live(conn, path)
    assert has_element?(detail, "h1", "Notes")
    assert :ok = perform_job(LibraryWorker, %{item_id: String.to_integer(id)})
    assert has_element?(detail, "#document-body", "Fake")
    assert response(get(conn, path <> "/download"), 200) == bytes
    {:ok, search, _} = live(conn, "/knowledge?q=Fake")
    assert has_element?(search, "#knowledge-results a[href='#{path}']")
    assert response(get(conn, "/knowledge/library/no-id/download"), 404)
  end

  test "RSS source form rejects unlisted hosts and accepts an allowed feed", %{conn: conn} do
    {:ok, view, _} = live(conn, "/source/sources/new?kind=rss")

    view
    |> form("#source-form",
      source: %{name: "Feed", config: %{url: "https://outside.example.org/feed"}}
    )
    |> render_submit()

    assert render(view) =~ "WEB_CONTENT_HOSTS"
    assert Singularity.Sources.list_sources() == []

    view
    |> form("#source-form",
      source: %{name: "Feed", config: %{url: "https://news.example.org/feed"}}
    )
    |> render_submit()

    [feed] = Singularity.Sources.list_sources()
    assert_redirect(view, "/source/sources/#{feed.id}")
  end
end
