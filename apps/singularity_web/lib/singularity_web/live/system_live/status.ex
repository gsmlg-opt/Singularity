defmodule SingularityWeb.SystemLive.Status do
  use SingularityWeb, :live_view

  import SingularityWeb.ItemComponents, only: [format_time: 1]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: dgettext("system", "System status"),
       status: Singularity.System.status(),
       checking: false,
       report: nil
     )}
  end

  @impl true
  def handle_event("refresh", _params, socket),
    do: {:noreply, assign(socket, status: Singularity.System.status())}

  def handle_event("retry-job", %{"id" => id}, socket) do
    socket =
      case Singularity.System.retry_job(id) do
        {:ok, _} ->
          put_flash(socket, :info, dgettext("system", "Job queued."))

        {:error, :already_active} ->
          put_flash(socket, :info, dgettext("system", "An equivalent job is already active."))

        _ ->
          put_flash(socket, :error, dgettext("system", "This job can no longer be retried."))
      end

    {:noreply, assign(socket, status: Singularity.System.status())}
  end

  def handle_event("check-files", _, socket), do: {:noreply, scan(socket)}

  def handle_event("quarantine", %{"key" => key}, socket) do
    report = socket.assigns.report

    if report && Enum.any?(report.issues, &(&1.key == key and &1.status == :orphan)) do
      case Singularity.System.quarantine(key) do
        {:ok, :quarantined} ->
          {:noreply,
           socket |> put_flash(:info, dgettext("system", "File moved to quarantine.")) |> scan()}

        _ ->
          {:noreply,
           put_flash(
             socket,
             :error,
             dgettext("system", "File no longer eligible or database busy. Check files again.")
           )}
      end
    else
      {:noreply, socket}
    end
  end

  defp scan(%{assigns: %{checking: true}} = socket), do: socket

  defp scan(socket) do
    socket
    |> assign(checking: true, report: nil)
    |> start_async(:scan, &Singularity.System.check_files/0)
  end

  @impl true
  def handle_async(:scan, {:ok, report}, socket),
    do: {:noreply, assign(socket, checking: false, report: report)}

  def handle_async(:scan, {:exit, _}, socket) do
    {:noreply,
     socket
     |> assign(checking: false)
     |> put_flash(:error, dgettext("system", "File check failed."))}
  end

  defp issue_label(:missing), do: dgettext("system", "Missing")
  defp issue_label(:invalid), do: dgettext("system", "Invalid metadata")
  defp issue_label(:corrupt), do: dgettext("system", "Damaged")
  defp issue_label(:unsafe), do: dgettext("system", "Unsafe or unreadable")
  defp issue_label(:orphan), do: dgettext("system", "Unreferenced")
  defp issue_label(:recent), do: dgettext("system", "Unreferenced for less than a day")

  defp operation("create"), do: dgettext("system", "Create snapshot")
  defp operation("verify"), do: dgettext("system", "Verify checksums")
  defp operation("restore"), do: dgettext("system", "Restore snapshot")

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:system} active="system-status">
      <div class="flex flex-wrap gap-4 items-center justify-between">
        <h1 class="text-2xl font-bold">{@page_title}</h1>
        <.dm_btn id="refresh-status" size="sm" variant="secondary" phx-click="refresh">
          <.dm_icon name="ui:refresh" class="h-4 w-4" />{dgettext("system", "Refresh")}
        </.dm_btn>
      </div>
      <div id="storage-stats" class="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
        <.dm_stat id="app-version" title={dgettext("system", "Version")} value={@status.version} />
        <.dm_stat
          title={dgettext("system", "Knowledge items")}
          value={to_string(@status.storage.items)}
          color="primary"
          description={
            dgettext("system", "%{count} archived versions", count: @status.storage.versions)
          }
        />
        <.dm_stat title={dgettext("system", "Database size")} value={@status.storage.database} />
        <.dm_stat
          title={dgettext("system", "Search indexes")}
          value={@status.storage.indexes}
          description={
            dgettext("system", "%{passages} passages · %{vectors} vectors",
              passages: @status.storage.passages,
              vectors: @status.storage.embeddings
            )
          }
        />
      </div>
      <section class="space-y-3">
        <h2 class="text-lg font-semibold">{dgettext("system", "Job queues")}</h2>
        <.dm_table id="queues" data={@status.queues} hover>
          <:col :let={queue} label={dgettext("system", "Queue")}>{queue.name}</:col>
          <:col :let={queue} label={dgettext("system", "Available")}>
            <span id={"queue-#{queue.name}-available"}>{queue.available}</span>
          </:col>
          <:col :let={queue} label={dgettext("system", "Scheduled")}>{queue.scheduled}</:col>
          <:col :let={queue} label={dgettext("system", "Executing")}>
            <span id={"queue-#{queue.name}-executing"}>{queue.executing}</span>
          </:col>
          <:col :let={queue} label={dgettext("system", "Retryable")}>
            <span id={"queue-#{queue.name}-retryable"}>{queue.retryable}</span>
          </:col>
          <:col :let={queue} label={dgettext("system", "Discarded")}>{queue.discarded}</:col>
        </.dm_table>
      </section>
      <section class="space-y-3">
        <h2 class="text-lg font-semibold">{dgettext("system", "Recent failures")}</h2>
        <p :if={@status.failed_jobs == []} class="text-sm text-on-surface-variant">
          {dgettext("system", "No jobs available for manual retry.")}
        </p>
        <.dm_table :if={@status.failed_jobs != []} id="failed-jobs" data={@status.failed_jobs} hover>
          <:col :let={job} label={dgettext("system", "Worker")}>
            {List.last(String.split(job.worker, "."))}
            <div class="text-sm text-on-surface-variant">{job.queue} · #{job.id}</div>
          </:col>
          <:col :let={job} label={dgettext("system", "Status")}>
            {if job.state == "discarded",
              do: dgettext("system", "Discarded"),
              else: dgettext("system", "Retryable")}
          </:col>
          <:col :let={job} label={dgettext("system", "Attempts")}>
            {job.attempt} / {job.max_attempts}
          </:col>
          <:col :let={job} label={dgettext("system", "Last attempt")}>
            {format_time(job.attempted_at)}
          </:col>
          <:col :let={job} label={dgettext("system", "Actions")} label_class="text-right">
            <.row_actions>
              <.row_action
                id={"retry-job-#{job.id}"}
                icon="ui:refresh"
                label={dgettext("system", "Retry job")}
                phx-click="retry-job"
                phx-value-id={job.id}
              />
            </.row_actions>
          </:col>
        </.dm_table>
      </section>
      <section class="space-y-3">
        <div class="flex flex-wrap gap-4 items-center justify-between">
          <h2 class="text-lg font-semibold">{dgettext("system", "File integrity")}</h2>
          <.dm_btn
            id="check-files"
            size="sm"
            variant="outline"
            phx-click="check-files"
            disabled={@checking}
          >
            {dgettext("system", "Check files")}
          </.dm_btn>
        </div>
        <p class="text-sm text-on-surface-variant">
          {dgettext(
            "system",
            "Verify originals and covers. Unreferenced files older than a day can be moved to quarantine."
          )}
        </p>
        <.dm_loading_spinner :if={@checking} size="sm" text={dgettext("system", "Checking files…")} />
        <div :if={@report} id="file-report" class="space-y-3">
          <p role="status">
            {dgettext("system", "%{files} files checked · %{bytes} bytes on disk · %{count} issues",
              files: @report.checked,
              bytes: @report.bytes,
              count: @report.issue_count
            )}
          </p>
          <p :if={@report.legacy_covers > 0} class="text-sm text-on-surface-variant">
            {dgettext("system", "%{count} older covers had only their format checked.",
              count: @report.legacy_covers
            )}
          </p>
          <p :if={@report.issue_count > length(@report.issues)}>
            {dgettext("system", "Showing the first 100 issues.")}
          </p>
          <.dm_table :if={@report.issues != []} id="file-issues" data={@report.issues} hover>
            <:col :let={issue} label={dgettext("system", "File")}>
              <span class="break-all">{issue.key}</span>
              <.link
                :if={issue.id}
                class="text-primary"
                navigate={~p"/knowledge/items/#{issue.id}/history"}
              >{dgettext("system", "Item %{id}", id: issue.id)}</.link>
            </:col>
            <:col :let={issue} label={dgettext("system", "Status")}>{issue_label(issue.status)}</:col>
            <:col :let={issue} label={dgettext("system", "Actions")} label_class="text-right">
              <.row_actions :if={issue.status == :orphan}>
                <.row_action
                  icon="ui:archive"
                  label={dgettext("system", "Quarantine file")}
                  destructive
                  phx-click="quarantine"
                  phx-value-key={issue.key}
                  data-confirm={dgettext("system", "Move this unreferenced file to quarantine?")}
                />
              </.row_actions>
            </:col>
          </.dm_table>
        </div>
      </section>
      <section class="space-y-3">
        <h2 class="text-lg font-semibold">{dgettext("system", "Backup and recovery")}</h2>
        <p class="text-sm text-on-surface-variant">
          {dgettext(
            "system",
            "Run bin/backup offline. Restore drills are recorded on the destination instance."
          )}
        </p>
        <p :if={@status.backups == []}>{dgettext("system", "No backup operations recorded yet.")}</p>
        <.dm_table :if={@status.backups != []} id="backup-events" data={@status.backups} hover>
          <:col :let={event} label={dgettext("system", "Operation")}>
            {operation(event.operation)}
          </:col>
          <:col :let={event} label={dgettext("system", "Finished")}>
            {format_time(event.inserted_at)}
          </:col>
          <:col :let={event} label={dgettext("system", "Status")}>
            <.dm_badge variant={if event.success, do: "success", else: "error"}>
              {if event.success, do: dgettext("system", "Success"), else: dgettext("system", "Failed")}
            </.dm_badge>
          </:col>
          <:col :let={event} label={dgettext("system", "Rows")}>{event.rows || "—"}</:col>
          <:col :let={event} label={dgettext("system", "Files")}>{event.files || "—"}</:col>
        </.dm_table>
      </section>
    </Layouts.app>
    """
  end
end
