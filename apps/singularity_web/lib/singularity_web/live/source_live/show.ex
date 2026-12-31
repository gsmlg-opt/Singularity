defmodule SingularityWeb.SourceLive.Show do
  use SingularityWeb, :live_view

  import SingularityWeb.ItemComponents, only: [format_time: 1]
  import SingularityWeb.RunComponents
  import SingularityWeb.SourceLive.Download, only: [download_summary: 1, collecting?: 1]
  import SingularityWeb.SourceLive.Sync

  alias Singularity.{Collection, Sources}
  alias SingularityWeb.SourceLive.Index

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    source = Sources.get_source!(id)

    if connected?(socket) do
      Collection.subscribe()
      if source.kind == "wikipedia", do: Collection.subscribe_download(source.id)
    end

    {:ok, load(socket, source)}
  end

  defp load(socket, source) do
    runs = Collection.list_runs(source.id)

    assign(socket,
      page_title: source.name,
      source: source,
      runs: runs,
      running: match?([%{status: "running"} | _], runs),
      download: if(source.kind == "wikipedia", do: Collection.download_status(source.id)),
      sync: Collection.sync_status(source.id)
    )
  end

  defp refresh(socket) do
    case Sources.get_source(socket.assigns.source.id) do
      nil -> push_navigate(socket, to: ~p"/source/sources")
      source -> load(socket, source)
    end
  end

  @impl true
  def handle_event("toggle", _params, socket) do
    source = socket.assigns.source

    case Sources.set_enabled(source, !source.enabled) do
      {:ok, _} ->
        {:noreply, refresh(socket)}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, dgettext("source", "Could not update this source."))}
    end
  end

  def handle_event("download", %{"action" => action}, socket)
      when action in ~w(pause resume cancel) do
    source = socket.assigns.source
    control = %{"pause" => :pause, "resume" => :resume, "cancel" => :cancel}
    result = Collection.control_download(source.id, Map.fetch!(control, action))
    socket = socket |> clear_flash() |> refresh()

    case result do
      :ok ->
        {:noreply, socket}

      {:error, _} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("source", "Could not change the download. Check its current status.")
         )}
    end
  end

  def handle_event(event, _params, socket) when event in ~w(collect backfill restart) do
    id = socket.assigns.source.id

    result =
      case event do
        "collect" ->
          case Sources.get_source(id) do
            %{enabled: true} -> Collection.enqueue(id)
            _ -> {:error, :unavailable}
          end

        "backfill" ->
          Collection.backfill(id)

        "restart" ->
          Collection.restart(id)
      end

    socket = socket |> clear_flash() |> refresh()

    case result do
      {:ok, _} ->
        {:noreply, put_flash(socket, :info, queued_message(event))}

      {:error, _} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext(
             "source",
             "Could not queue this request. Check the source status and current run."
           )
         )}
    end
  end

  defp queued_message("collect"), do: dgettext("source", "Collection queued")
  defp queued_message("backfill"), do: dgettext("source", "Backfill queued")
  defp queued_message("restart"), do: dgettext("source", "Restart queued")

  @impl true
  def handle_info(
        {:fetch_run, %{source_id: source_id}},
        %{assigns: %{source: %{id: source_id}}} = socket
      ) do
    {:noreply, refresh(socket)}
  end

  def handle_info({:fetch_run, _run}, socket), do: {:noreply, socket}

  def handle_info({:download, id}, %{assigns: %{source: %{id: id, kind: "wikipedia"}}} = socket) do
    {:noreply, assign(socket, download: Collection.download_status(id))}
  end

  def handle_info({:download, _id}, socket), do: {:noreply, socket}

  # Private feed URLs can carry credentials in their path and query string.
  defp config_label(%{kind: "rss", config: %{"url" => url}}) when is_binary(url),
    do: URI.parse(url).host || "—"

  defp config_label(%{kind: "wikipedia"}), do: "enwiki_namespace_0"

  defp config_label(source) do
    case Sources.fetch_source_type(source.kind) do
      {:ok, %{fields: [_ | _] = fields}} ->
        source.config |> Map.take(Enum.map(fields, &Atom.to_string(&1.name))) |> Jason.encode!()

      _ ->
        "—"
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:source} active="source-sources">
      <header class="flex flex-wrap items-center justify-between gap-3">
        <h1 class="min-w-0 text-2xl font-bold [overflow-wrap:anywhere]">{@source.name}</h1>
        <div class="flex flex-wrap gap-2">
          <.dm_btn
            :if={@source.enabled and not collecting?(@download)}
            size="sm"
            variant="secondary"
            id="collect-now"
            phx-click="collect"
            disabled={@running and not @sync.pending}
            phx-disable-with={dgettext("source", "Queuing…")}
          >
            <%= cond do %>
              <% @sync.pending -> %>
                {dgettext("source", "Resume collection")}
              <% @running -> %>
                {dgettext("source", "Running")}
              <% true -> %>
                {dgettext("source", "Collect now")}
            <% end %>
          </.dm_btn>
          <.dm_btn size="sm" variant="outline" id="toggle-source" phx-click="toggle">
            {if @source.enabled, do: dgettext("source", "Disable"), else: dgettext("source", "Enable")}
          </.dm_btn>
          <.dm_btn size="sm" variant="outline" navigate={~p"/source/sources/#{@source.id}/edit"}>
            {dgettext("source", "Edit")}
          </.dm_btn>
        </div>
      </header>

      <dl class="grid grid-cols-[minmax(0,10rem)_1fr] gap-1 text-sm">
        <dt class="text-on-surface-variant">{dgettext("source", "Type")}</dt>
        <dd>{Index.type_label(@source)}</dd>
        <dt class="text-on-surface-variant">
          {if @source.kind == "rss",
            do: dgettext("source", "Feed host"),
            else: dgettext("source", "Config")}
        </dt>
        <dd class="min-w-0 break-all"><code>{config_label(@source)}</code></dd>
        <dt class="text-on-surface-variant">{dgettext("source", "Interval")}</dt>
        <dd>
          {if @source.kind == "wikipedia",
            do: dgettext("source", "Monthly on day 2 at 02:00 Shanghai time"),
            else: dngettext("source", "%{count} minute", "%{count} minutes", @source.interval_minutes)}
        </dd>
        <dt class="text-on-surface-variant">{dgettext("source", "Status")}</dt>
        <dd>{Index.enabled_label(@source.enabled)}</dd>
        <dt class="text-on-surface-variant">{dgettext("source", "Next run")}</dt>
        <dd>{if @source.enabled, do: format_time(@source.next_run_at), else: "—"}</dd>
      </dl>

      <.link
        :if={@source.kind == "wikipedia"}
        id="open-wikipedia"
        class="inline-flex items-center gap-2 text-primary hover:underline"
        navigate={~p"/knowledge/wikipedia"}
      >
        <.dm_icon name="ui:book-open" class="size-4" aria-hidden="true" />
        {dgettext("source", "Read English Wikipedia and manage snapshots")}
      </.link>

      <.download_summary :if={@download} download={@download} enabled={@source.enabled} />
      <.sync_summary :if={@sync.supported} sync={@sync} />

      <section class="space-y-3">
        <h2 class="text-lg font-semibold">{dgettext("source", "Recent runs")}</h2>
        <p :if={@runs == []} id="runs-empty" class="text-sm text-on-surface-variant">
          {dgettext("source", "No collection has run yet.")}
        </p>
        <.dm_table :if={@runs != []} id="runs" data={@runs} hover>
          <:col :let={run} label={dgettext("source", "Started")}>
            <.link navigate={~p"/source/runs/#{run.id}"} class="font-medium hover:underline">
              {format_time(run.started_at)}
            </.link>
            <p class="text-sm text-on-surface-variant line-clamp-1">{mode_label(run.mode)}</p>
          </:col>
          <:col :let={run} label={dgettext("source", "Status")}><.run_status run={run} /></:col>
          <:col :let={run} label={dgettext("source", "Finished")}>
            {format_time(run.finished_at)}
          </:col>
          <:col :let={run} label={dgettext("source", "Items")}>{run.item_count}</:col>
          <:col :let={run} label={dgettext("source", "Skipped")}>{run.skipped_count}</:col>
          <:col :let={run} label={dgettext("source", "Error")}>{run.error}</:col>
        </.dm_table>
      </section>
    </Layouts.app>
    """
  end
end
