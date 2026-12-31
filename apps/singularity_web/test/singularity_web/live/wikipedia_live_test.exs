defmodule SingularityWeb.WikipediaLiveTest do
  use SingularityWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Singularity.{Collection, Knowledge, Repo, Sources}
  alias Singularity.Wikipedia.Store

  @moduletag :tmp_dir

  defp article do
    Path.expand("../../../../singularity/test/fixtures/wikipedia/article.ndjson", __DIR__)
    |> File.read!()
    |> JSON.decode!()
  end

  defp import_snapshot(tmp, version, records) do
    path = Path.join(tmp, version <> ".tar.gz")
    contents = Enum.map_join(records, "\n", &JSON.encode!/1) <> "\n"

    :ok =
      :erl_tar.create(String.to_charlist(path), [{~c"articles.ndjson", contents}], [:compressed])

    Store.import!(path, %{
      version: version,
      date_modified: "2026-12-01T00:01:00Z",
      record_count: length(records)
    })
  end

  defp seed_download(source, state, attributes \\ %{}) do
    progress =
      Map.merge(
        %{
          "state" => state,
          "bytes" => 268_435_456,
          "total" => 1_073_741_824,
          "completed_parts" => 2,
          "total_parts" => 8,
          "bytes_per_second" => 8_388_608,
          "eta_seconds" => 96
        },
        attributes
      )

    Repo.update!(Ecto.Changeset.change(source, download: progress))
  end

  test "the opt-in source has a calendar schedule and one instance", %{conn: conn} do
    {:ok, index, _} = live(conn, ~p"/knowledge/wikipedia")
    assert has_element?(index, "#section-menu-navigation[data-active-nav='knowledge-wikipedia']")
    assert has_element?(index, "#wikipedia-empty")
    assert has_element?(index, "#wikipedia-add")
    refute has_element?(index, "#wikipedia-articles")

    {:ok, picker, _} = live(conn, ~p"/source/sources/new")
    assert has_element?(picker, "#type-wikipedia", "English Wikipedia")
    {:ok, form_view, _} = live(conn, ~p"/source/sources/new?kind=wikipedia")
    refute has_element?(form_view, "#source-interval")
    assert has_element?(form_view, "#wikipedia-setup", "02:00 Shanghai")
    assert has_element?(form_view, "#wikipedia-setup", "WIKIMEDIA_ENTERPRISE_USERNAME")

    form_view |> form("#source-form", source: %{name: "Encyclopedia"}) |> render_submit()
    assert [%{kind: "wikipedia"} = source] = Sources.list_sources()
    assert_redirect(form_view, ~p"/source/sources/#{source.id}")

    {:ok, settings, _} = live(conn, ~p"/source/sources/#{source.id}")
    assert has_element?(settings, "#open-wikipedia[href='/knowledge/wikipedia']")
    assert has_element?(settings, "dd", "Monthly")
    assert has_element?(settings, "#collect-now")
    refute has_element?(settings, "#source-download")
    {:ok, index, _} = live(conn, ~p"/knowledge/wikipedia")
    assert has_element?(index, "#wikipedia-source[href='/source/sources/#{source.id}']")
    refute has_element?(index, "#wikipedia-add")

    {:ok, duplicate, _} = live(conn, ~p"/source/sources/new?kind=wikipedia")
    duplicate |> form("#source-form", source: %{name: "Duplicate"}) |> render_submit()
    assert has_element?(duplicate, "#wikipedia-setup [data-role=error]")
    assert [_] = Sources.list_sources()
  end

  test "the source page tracks progress and controls the download", %{conn: conn} do
    {:ok, source} = Sources.create_source(%{name: "Encyclopedia", kind: "wikipedia"})
    seed_download(source, "downloading")

    {:ok, index, _} = live(conn, ~p"/source/sources")

    assert has_element?(
             index,
             "#manage-download-#{source.id}[href='/source/sources/#{source.id}']"
           )

    refute has_element?(index, "#collect-#{source.id}")

    {:ok, view, _} = live(conn, ~p"/source/sources/#{source.id}")
    assert has_element?(view, "#download-state", "Downloading")
    assert has_element?(view, "#download-progress[role=progressbar][aria-valuenow='268435456']")
    assert has_element?(view, "#download-bytes", "256.0 MiB of 1.0 GiB")
    assert has_element?(view, "#source-download", "25.0%")
    assert has_element?(view, "#download-parts", "2 of 8")
    assert has_element?(view, "#download-speed", "8.0 MiB/s")
    assert has_element?(view, "#download-eta", "00:01:36")
    assert has_element?(view, "#cancel-download[data-confirm]")
    refute has_element?(view, "#collect-now")

    seed_download(source, "downloading", %{
      "bytes" => 536_870_912,
      "completed_parts" => 4,
      "eta_seconds" => nil
    })

    send(view.pid, {:download, source.id + 1})
    assert has_element?(view, "#download-parts", "2 of 8")
    send(view.pid, {:download, source.id})
    assert has_element?(view, "#download-parts", "4 of 8")
    assert has_element?(view, "#download-eta", "—")

    view |> element("#pause-download") |> render_click()
    assert Collection.download_status(source.id).state == :paused
    assert has_element?(view, "#download-state", "Paused")
    assert has_element?(view, "#resume-download")
    refute has_element?(view, "#collect-now")
    refute has_element?(view, "#download-speed")

    view |> element("#toggle-source") |> render_click()
    refute has_element?(view, "#resume-download")
    assert has_element?(view, "#cancel-download[data-confirm]")
    view |> element("#toggle-source") |> render_click()
    view |> element("#resume-download") |> render_click()
    assert Collection.download_status(source.id).state == :queued
    assert has_element?(view, "#download-state", "Queued")
    refute has_element?(view, "#resume-download")
  end

  test "cancellation and completed downloads never offer stale controls", %{conn: conn} do
    {:ok, source} = Sources.create_source(%{name: "Encyclopedia", kind: "wikipedia"})
    seed_download(source, "failed")
    {:ok, view, _} = live(conn, ~p"/source/sources/#{source.id}")
    assert has_element?(view, "#download-state", "Failed")
    view |> element("#cancel-download[data-confirm]") |> render_click()
    assert Collection.download_status(source.id).state in [:cancelled, :cancelling]
    refute has_element?(view, "#cancel-download")

    seed_download(source, "cancelled", %{"bytes" => 0, "total" => 0})
    send(view.pid, {:download, source.id})
    assert has_element?(view, "#download-state", "Cancelled")
    assert has_element?(view, "#collect-now")
    refute has_element?(view, "#download-progress")

    seed_download(source, "complete", %{"bytes" => 1_073_741_824, "completed_parts" => 8})
    send(view.pid, {:download, source.id})
    assert has_element?(view, "#download-state", "Downloaded")
    assert has_element?(view, "#download-parts", "8 of 8")
    refute has_element?(view, "#cancel-download")
    refute has_element?(view, "#pause-download")
  end

  test "browse, search and switch snapshots without accepting a stale rollback", %{
    conn: conn,
    tmp_dir: tmp
  } do
    old = article()
    initial = import_snapshot(tmp, "snapshot1", [old])

    records =
      for n <- 1..30 do
        Map.merge(old, %{
          "identifier" => n,
          "name" => "Example #{n}",
          "sections" => [],
          "abstract" => "Entry"
        })
      end

    import_snapshot(tmp, "snapshot2", [old | records])

    {:ok, view, _} = live(conn, ~p"/knowledge/wikipedia")
    assert has_element?(view, "#wikipedia-active", "snapshot2")
    assert has_element?(view, "#wikipedia-previous", "snapshot1")
    assert has_element?(view, "#wikipedia-rollback[data-confirm]")
    view |> element("#page-next") |> render_click()
    assert_patch(view, ~p"/knowledge/wikipedia?page=2")
    assert has_element?(view, "#page-prev")
    view |> form("#wikipedia-filters", filters: %{q: "Josephine"}) |> render_submit()
    assert_patch(view, ~p"/knowledge/wikipedia?q=Josephine")

    assert has_element?(
             view,
             "#wikipedia-255083 a[href='/knowledge/wikipedia/255083']",
             "Josephine Baker"
           )

    refute has_element?(view, "#page-next")

    view
    |> form("#wikipedia-filters", filters: %{q: "notarealencyclopediaarticle"})
    |> render_change()

    assert has_element?(view, "#wikipedia-no-matches")
    refute has_element?(view, "#wikipedia-articles")

    view |> element("#wikipedia-rollback") |> render_click()
    assert_patch(view, ~p"/knowledge/wikipedia")
    assert has_element?(view, "#wikipedia-active", "snapshot1")
    render_click(view, "rollback", %{"previous" => to_string(initial.id)})
    assert Knowledge.wikipedia_status().active.id == initial.id
  end

  test "articles preserve sections, original revision, references and safe attribution", %{
    conn: conn,
    tmp_dir: tmp
  } do
    row = article()

    unsafe = %{
      "identifier" => "ref2",
      "metadata" => %{"title" => "<script>unsafe</script>", "url" => "javascript:alert(1)"}
    }

    row = Map.update!(row, "references", &[unsafe | &1])
    import_snapshot(tmp, "snapshot1", [row])

    {:ok, view, html} = live(conn, ~p"/knowledge/wikipedia/255083")
    assert has_element?(view, "h1", "Josephine Baker")
    assert has_element?(view, "a[href='#section-2']", "Career")
    assert has_element?(view, "#section-2", "She danced in Paris.")
    assert has_element?(view, "#section-3", "Zouzou")
    assert has_element?(view, "#wikipedia-facts", "1906")
    assert has_element?(view, "#wikipedia-table", "1927")
    assert has_element?(view, "#article-source", "CC-BY-SA-4.0")
    assert has_element?(view, "#article-source", "Q151972")
    assert has_element?(view, "#article-source", "snapshot1")
    assert has_element?(view, "#wikipedia-original[href^='/out?']", "1234567890")
    assert has_element?(view, "#wikipedia-references a[href^='/out?']", "Performance archive")
    assert html =~ "&lt;script&gt;unsafe&lt;/script&gt;"
    refute html =~ "javascript:alert"
    refute has_element?(view, "#wikipedia-article a[href^='http']")
  end
end
