defmodule SingularityWeb.SourceSyncLiveTest do
  use SingularityWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Singularity.Fixtures
  alias Singularity.{Collection, Sources}
  alias Singularity.Knowledge.WebContent

  @feed """
  <rss><channel>
    <!-- private raw response -->
    <item><title>Source guide</title><link>https://news.example.org/guide</link></item>
  </channel></rss>
  """

  setup do
    HTTP.Test.verify_on_exit!()
  end

  defp feed_source do
    source_fixture(
      kind: "rss",
      name: "Engineering",
      config: %{"url" => "https://news.example.org/private-path/feed?key=private-key"}
    )
  end

  defp collect(source) do
    HTTP.Test.expect(WebContent, fn _ -> HTTP.Test.text(@feed) end)
    {:ok, run} = Collection.run(source)
    run
  end

  test "feed details keep private links out of sync controls and allow a backfill", %{conn: conn} do
    source = feed_source()
    {:ok, view, html} = live(conn, ~p"/source/sources/#{source.id}")
    assert html =~ "news.example.org"
    refute html =~ "private-path"
    refute html =~ "private-key"
    assert has_element?(view, "#sync-archive", "0 pages")
    assert has_element?(view, "#backfill-source[data-confirm]")
    view |> element("#toggle-source") |> render_click()
    refute Sources.get_source!(source.id).enabled
    assert has_element?(view, "#backfill-source[disabled]")
    refute has_element?(view, "#collect-now")
    view |> element("#toggle-source") |> render_click()
    assert view |> element("#backfill-source") |> render_click() =~ "Backfill queued"
    assert has_element?(view, "#collect-now", "Resume collection")
    refute has_element?(view, "#collect-now[disabled]")
    assert has_element?(view, "#restart-source[data-confirm]")
  end

  test "a completed feed links to its archive and allows local replay", %{conn: conn} do
    source = feed_source()
    run = collect(source)
    {:ok, details, _} = live(conn, ~p"/source/sources/#{source.id}")
    assert has_element?(details, "#sync-archive", "1 page")
    assert has_element?(details, "#runs a[href='/source/runs/#{run.id}']")
    {:ok, view, html} = live(conn, ~p"/source/runs/#{run.id}")
    assert has_element?(view, "#run-details", "Duplicates")

    assert has_element?(
             view,
             "#archive-pages",
             Base.encode16(:crypto.hash(:sha256, @feed), case: :lower)
           )

    assert has_element?(view, "#replay-run[data-confirm]")
    refute html =~ "private raw response"
    refute html =~ "private-key"
    assert view |> element("#replay-run") |> render_click() =~ "Replay queued"
  end

  test "a newer run disables replay of the old one without losing a change filter", %{conn: conn} do
    source = feed_source()
    run = collect(source)
    {:ok, view, _} = live(conn, ~p"/source/runs/#{run.id}?change=added")
    assert has_element?(view, "#replay-run")
    next = collect(source)
    send(view.pid, {:fetch_run, next})
    assert has_element?(view, "#filter-added[aria-current='page']")
    assert has_element?(view, "#run-changes", "Source guide")
    refute has_element?(view, "#replay-run")
  end

  test "legacy collectors do not advertise archive operations", %{conn: conn} do
    source = source_fixture()
    run = fetch_run_fixture(source)
    {:ok, details, _} = live(conn, ~p"/source/sources/#{source.id}")
    assert has_element?(details, "#collect-now")
    refute has_element?(details, "#source-sync")
    {:ok, history, _} = live(conn, ~p"/source/runs/#{run.id}")
    refute has_element?(history, "#run-archive")
  end
end
