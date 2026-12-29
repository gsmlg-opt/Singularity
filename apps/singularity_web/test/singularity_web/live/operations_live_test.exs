defmodule SingularityWeb.OperationsLiveTest do
  use SingularityWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Singularity.Fixtures
  alias Singularity.{Knowledge, Repo, DataDir}

  @tag :tmp_dir
  test "shows operational history, retries failed jobs and quarantines an orphan", %{
    conn: conn,
    tmp_dir: tmp
  } do
    old = DataDir.root()
    Application.put_env(:singularity, :data_dir, tmp)
    on_exit(fn -> Application.put_env(:singularity, :data_dir, old) end)
    file = Path.join(DataDir.path!("documents"), String.duplicate("b", 64))
    File.write!(file, "orphan")
    File.touch!(file, System.os_time(:second) - 90_000)
    {:ok, job} = Knowledge.enqueue_details(project_fixture().id)

    Repo.update_all(Styx.Job,
      set: [state: "discarded", attempt: 5, errors: [%{"error" => "private-error"}]]
    )

    Singularity.System.Events.record!("verify", {:ok, %{rows: 123, files: 4}})
    {:ok, view, html} = live(conn, ~p"/system/status")
    refute html =~ "private-error"
    assert has_element?(view, "#backup-events", "Verify checksums")
    assert has_element?(view, "#failed-jobs", "FetchDetailsWorker")
    view |> element("#retry-job-#{job.id}") |> render_click()
    refute has_element?(view, "#failed-jobs")
    view |> element("#check-files") |> render_click()
    render_async(view)
    assert has_element?(view, "#file-issues", "Unreferenced")
    view |> element("#file-issues [phx-click='quarantine']") |> render_click()
    render_async(view)
    refute has_element?(view, "#file-issues")
    refute File.exists?(file)
  end
end
