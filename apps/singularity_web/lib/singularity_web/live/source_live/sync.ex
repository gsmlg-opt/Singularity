defmodule SingularityWeb.SourceLive.Sync do
  @moduledoc false
  use SingularityWeb, :html

  import SingularityWeb.ItemComponents, only: [format_time: 1, format_count: 1]

  def mode_label("backfill"), do: dgettext("source", "Backfill")
  def mode_label("replay"), do: dgettext("source", "Replay")
  def mode_label(_), do: dgettext("source", "Sync")

  attr :sync, :map, required: true

  def sync_summary(assigns) do
    ~H"""
    <.dm_card id="source-sync">
      <header class="flex flex-wrap items-center justify-between gap-3">
        <h2 class="text-lg font-semibold">{dgettext("source", "Sync and archive")}</h2>
        <.dm_btn
          :if={!@sync.pending}
          id="backfill-source"
          size="sm"
          variant="outline"
          disabled={@sync.paused}
          phx-click="backfill"
          phx-disable-with={dgettext("source", "Queuing…")}
          data-confirm={
            dgettext("source", "Fetch all available pages again, including unchanged pages?")
          }
        >
          {dgettext("source", "Backfill")}
        </.dm_btn>
        <.dm_btn
          :if={@sync.pending}
          id="restart-source"
          size="sm"
          variant="error"
          disabled={@sync.paused}
          phx-click="restart"
          phx-disable-with={dgettext("source", "Queuing…")}
          data-confirm={
            dgettext(
              "source",
              "Discard the unfinished checkpoint and fetch the source again from the first page?"
            )
          }
        >
          {dgettext("source", "Restart from first page")}
        </.dm_btn>
      </header>
      <dl class="grid grid-cols-[minmax(0,10rem)_1fr] gap-1 text-sm">
        <dt class="text-on-surface-variant">{dgettext("source", "Last success")}</dt>
        <dd>{format_time(@sync.last_success_at)}</dd>
        <dt class="text-on-surface-variant">{dgettext("source", "Checkpoint")}</dt>
        <dd id="sync-checkpoint" role="status">
          <%= if @sync.pending do %>
            {mode_label(@sync.mode)} · {dngettext(
              "source",
              "%{count} page saved",
              "%{count} pages saved",
              @sync.pages
            )}
          <% else %>
            {dgettext("source", "No unfinished work")}
          <% end %>
        </dd>
        <dt class="text-on-surface-variant">{dgettext("source", "Raw archive")}</dt>
        <dd id="sync-archive" class="tabular-nums">
          <span>{dngettext("source", "%{count} page", "%{count} pages", @sync.archived_pages)}</span>
          <span>·</span>
          <span>{dgettext("source", "%{size} bytes", size: format_count(@sync.archived_bytes))}</span>
        </dd>
      </dl>
      <p class="text-sm text-on-surface-variant">
        <%= cond do %>
          <% @sync.paused -> %>
            {dgettext("source", "Enable this source to continue collecting.")}
          <% @sync.pending -> %>
            {dgettext("source", "The next collection continues from the saved checkpoint.")}
          <% true -> %>
            {dgettext(
              "source",
              "Regular syncs reuse unchanged pages when possible. Backfill fetches every page still available upstream."
            )}
        <% end %>
      </p>
    </.dm_card>
    """
  end

  attr :run, :map, required: true
  attr :pages, :list, required: true
  attr :sync, :map, required: true

  attr :replayable, :boolean, required: true

  def archive(assigns) do
    ~H"""
    <section id="run-archive" class="space-y-3">
      <header class="flex flex-wrap items-center justify-between gap-3">
        <h2 class="text-lg font-semibold">{dgettext("source", "Raw archive")}</h2>
        <.dm_btn
          :if={@replayable}
          id="replay-run"
          size="sm"
          variant="secondary"
          disabled={@sync.paused or @sync.pending or not @sync.supported}
          phx-click="replay"
          phx-disable-with={dgettext("source", "Queuing…")}
          data-confirm={
            dgettext(
              "source",
              "Parse this archive again and apply any changes? Items absent from the archive will be kept."
            )
          }
        >
          {dgettext("source", "Replay archive")}
        </.dm_btn>
      </header>
      <p :if={@replayable} class="text-sm text-on-surface-variant">
        <%= if @sync.paused or @sync.pending or not @sync.supported do %>
          {dgettext("source", "Replay requires an enabled source with no unfinished collection.")}
        <% else %>
          {dgettext("source", "Replay reads the saved responses locally using the current parser.")}
        <% end %>
      </p>
      <p :if={@run.replayable and not @replayable} class="text-sm text-on-surface-variant">
        {dgettext(
          "source",
          "Only the latest successful archive for the current source configuration can be replayed."
        )}
      </p>
      <p :if={@pages == []} class="text-sm text-on-surface-variant">
        {dgettext("source", "No archived pages are available for this run.")}
      </p>
      <.dm_table :if={@pages != []} id="archive-pages" data={@pages} hover>
        <:col :let={page} label={dgettext("source", "Page")}>{page.position}</:col>
        <:col :let={page} label={dgettext("source", "Origin")}>
          <%= cond do %>
            <% @run.mode == "replay" -> %>
              {dgettext("source", "Archive")}
            <% page.cached -> %>
              {dgettext("source", "Reused")}
            <% true -> %>
              {dgettext("source", "Downloaded")}
          <% end %>
        </:col>
        <:col :let={page} label={dgettext("source", "Entries")}>{format_count(page.entries)}</:col>
        <:col :let={page} label={dgettext("source", "Bytes")}>{format_count(page.bytes)}</:col>
        <:col :let={page} label={dgettext("source", "SHA-256")}>
          <code class="block max-w-xs break-all text-xs">{page.digest}</code>
        </:col>
      </.dm_table>
      <p :if={length(@pages) == 100 and @run.page_count > 100} class="text-xs text-on-surface-variant">
        {dgettext("source", "Showing the first 100 archived pages.")}
      </p>
    </section>
    """
  end
end
