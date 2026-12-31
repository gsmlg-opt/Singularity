defmodule SingularityWeb.SourceLive.Download do
  @moduledoc false
  use SingularityWeb, :html

  import SingularityWeb.ItemComponents, only: [format_count: 1]

  def collecting?(nil), do: false
  def collecting?(download), do: download.state in [:downloading, :queued, :paused, :cancelling]

  attr :download, :map, required: true
  attr :enabled, :boolean, required: true

  def download_summary(assigns) do
    ~H"""
    <.dm_card id="source-download">
      <header class="flex flex-wrap items-center justify-between gap-3">
        <div class="flex flex-wrap items-center gap-2">
          <h2 class="text-lg font-semibold">{dgettext("source", "Snapshot download")}</h2>
          <span id="download-state" role="status">
            <.dm_badge size="sm" variant={variant(@download.state)}>
              {label(@download.state)}
            </.dm_badge>
          </span>
        </div>
        <div class="flex flex-wrap gap-2">
          <.dm_btn
            :if={@download.state == :downloading}
            id="pause-download"
            size="sm"
            variant="outline"
            phx-click="download"
            phx-value-action="pause"
            phx-disable-with={dgettext("source", "Pausing…")}
          >
            {dgettext("source", "Pause")}
          </.dm_btn>
          <.dm_btn
            :if={@download.state == :paused and @enabled}
            id="resume-download"
            size="sm"
            variant="secondary"
            phx-click="download"
            phx-value-action="resume"
            phx-disable-with={dgettext("source", "Queuing…")}
          >
            {dgettext("source", "Resume")}
          </.dm_btn>
          <.dm_btn
            :if={@download.state in [:downloading, :paused, :failed]}
            id="cancel-download"
            size="sm"
            variant="error"
            phx-click="download"
            phx-value-action="cancel"
            phx-disable-with={dgettext("source", "Cancelling…")}
            data-confirm={
              dgettext(
                "source",
                "Cancel this download and discard its partial file? Published snapshots will stay available."
              )
            }
          >
            {dgettext("source", "Cancel download")}
          </.dm_btn>
        </div>
      </header>

      <div
        :if={@download.total > 0 and @download.state != :cancelled}
        class="space-y-3 text-sm tabular-nums"
      >
        <div class="flex flex-wrap items-center justify-between gap-2">
          <span id="download-bytes">
            {dgettext("source", "%{received} of %{total}",
              received: size(@download.bytes),
              total: size(@download.total)
            )}
          </span>
          <span class="font-medium">{percentage(@download)}</span>
        </div>
        <.dm_progress
          id="download-progress"
          value={@download.bytes}
          max={@download.total}
          size="sm"
          label_text={dgettext("source", "Snapshot download")}
          aria-valuetext={percentage(@download)}
        />
        <dl class="grid grid-cols-[minmax(0,10rem)_1fr] gap-1">
          <dt class="text-on-surface-variant">{dgettext("source", "Completed parts")}</dt>
          <dd id="download-parts">
            {dgettext("source", "%{completed} of %{total}",
              completed: format_count(@download.completed_parts),
              total: format_count(@download.total_parts)
            )}
          </dd>
          <%= if @download.state == :downloading do %>
            <dt class="text-on-surface-variant">{dgettext("source", "Speed")}</dt>
            <dd id="download-speed">
              {dgettext("source", "%{rate}/s", rate: size(@download.bytes_per_second))}
            </dd>
            <dt class="text-on-surface-variant">{dgettext("source", "Time remaining")}</dt>
            <dd id="download-eta">{duration(@download.eta_seconds)}</dd>
          <% end %>
        </dl>
      </div>

      <p :if={@download.state == :paused and not @enabled} class="text-sm text-on-surface-variant">
        {dgettext("source", "Enable this source to resume the download.")}
      </p>
      <p :if={@download.state == :complete} class="text-sm text-on-surface-variant">
        {dgettext("source", "Check the latest run for the import status.")}
      </p>
    </.dm_card>
    """
  end

  defp label(:downloading), do: dgettext("source", "Downloading")
  defp label(:queued), do: dgettext("source", "Queued")
  defp label(:paused), do: dgettext("source", "Paused")
  defp label(:cancelled), do: dgettext("source", "Cancelled")
  defp label(:cancelling), do: dgettext("source", "Cancelling…")
  defp label(:failed), do: dgettext("source", "Failed")
  defp label(:complete), do: dgettext("source", "Downloaded")

  defp variant(:complete), do: "success"
  defp variant(:failed), do: "error"
  defp variant(state) when state in [:paused, :cancelled, :cancelling], do: "warning"
  defp variant(_), do: "info"

  defp percentage(download), do: "#{div(download.bytes * 1000, download.total) / 10}%"

  defp size(bytes) when bytes >= 1_073_741_824,
    do: dgettext("source", "%{value} GiB", value: Float.round(bytes / 1_073_741_824, 2))

  defp size(bytes) when bytes >= 1_048_576,
    do: dgettext("source", "%{value} MiB", value: Float.round(bytes / 1_048_576, 2))

  defp size(bytes) when bytes >= 1_024,
    do: dgettext("source", "%{value} KiB", value: Float.round(bytes / 1_024, 2))

  defp size(bytes), do: dgettext("source", "%{value} B", value: bytes)

  defp duration(nil), do: "—"

  defp duration(seconds) do
    [div(seconds, 3600), rem(div(seconds, 60), 60), rem(seconds, 60)]
    |> Enum.map_join(":", fn part -> String.pad_leading(to_string(part), 2, "0") end)
  end
end
