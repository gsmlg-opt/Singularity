defmodule SingularityWeb.KnowledgeLive.WikipediaIndex do
  use SingularityWeb, :live_view

  alias Singularity.{Collection, Knowledge}
  import SingularityWeb.KnowledgeSearch

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Collection.subscribe()

    {:ok,
     socket
     |> assign(page_title: dgettext("knowledge", "English Wikipedia"))
     |> stream_configure(:articles, dom_id: &"wikipedia-#{&1.page_id}")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> assign(query: query(params["q"]), page: page(params["page"]))
     |> refresh()}
  end

  @impl true
  def handle_event("filter", %{"filters" => filters}, socket) do
    {:noreply, push_patch(socket, to: index_path(query(filters["q"]), 1))}
  end

  def handle_event("rollback", %{"previous" => id}, socket) do
    previous = socket.assigns.status.previous

    if previous && to_string(previous.id) == id &&
         Collection.rollback_wikipedia(previous.id) == :ok do
      {:noreply,
       socket
       |> put_flash(:info, dgettext("knowledge", "Switched to the previous Wikipedia snapshot."))
       |> push_patch(to: ~p"/knowledge/wikipedia")}
    else
      {:noreply,
       socket
       |> put_flash(
         :error,
         dgettext(
           "knowledge",
           "Could not switch snapshots. Check the available versions and collection status."
         )
       )
       |> refresh()}
    end
  end

  @impl true
  def handle_info({:fetch_run, %{source_id: id, status: "ok"}}, socket) do
    source_id = socket.assigns.status.source_id

    if source_id == id or is_nil(source_id) do
      {:noreply, refresh(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:fetch_run, _run}, socket), do: {:noreply, socket}

  defp refresh(socket) do
    status = Knowledge.wikipedia_status()
    %{query: query, page: page} = socket.assigns

    {rows, more} =
      if status.active, do: Knowledge.wikipedia_articles(query, page), else: {[], false}

    socket
    |> assign(status: status, more: more, count: length(rows))
    |> stream(:articles, rows, reset: true)
  end

  defp query(value) when is_binary(value) and byte_size(value) <= 1024,
    do: value |> String.replace(<<0>>, "") |> String.trim() |> String.slice(0, 256)

  defp query(_value), do: ""

  defp page(value) when is_binary(value) and byte_size(value) <= 7 do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp page(_value), do: 1

  defp index_path(query, page) do
    filters = Map.reject(%{q: query, page: page}, fn {_, value} -> value in ["", 1] end)

    if filters == %{}, do: ~p"/knowledge/wikipedia", else: ~p"/knowledge/wikipedia?#{filters}"
  end

  defp summary(snapshot) do
    dngettext("knowledge", "%{count} article", "%{count} articles", snapshot.article_count)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:knowledge} active="knowledge-wikipedia">
      <.search_toolbar
        :if={@status.active}
        id="wikipedia-filters"
        title={@page_title}
        icon="ui:archive"
        count_id="wikipedia-count"
        count_text={summary(@status.active)}
        query={@query}
        placeholder={dgettext("knowledge", "Search titles and article text")}
        reset_path={if @query != "" or @page != 1, do: ~p"/knowledge/wikipedia"}
      />

      <header :if={!@status.active} id="wikipedia-empty" class="space-y-3">
        <h1 class="text-2xl font-bold">{@page_title}</h1>
        <p class="max-w-2xl text-sm leading-relaxed text-on-surface-variant">
          {dgettext(
            "knowledge",
            "Search the full encyclopedia and read articles offline once the first snapshot is ready."
          )}
        </p>
      </header>

      <section
        id="wikipedia-status"
        aria-label={dgettext("knowledge", "Wikipedia snapshots")}
        class="space-y-3"
      >
        <div class="flex flex-wrap items-center justify-between gap-3 text-sm">
          <p class="flex flex-wrap items-center gap-2">
            <.dm_icon name="ui:calendar" class="size-4" aria-hidden="true" />
            <%= if @status.active do %>
              {dgettext("knowledge", "Snapshot from %{date}",
                date: String.slice(@status.active.date_modified, 0, 10)
              )}
            <% else %>
              {dgettext("knowledge", "No published snapshot yet.")}
            <% end %>
          </p>
          <.link
            :if={@status.source_id}
            id="wikipedia-source"
            navigate={~p"/source/sources/#{@status.source_id}"}
            class="text-primary hover:underline"
          >
            {dgettext("knowledge", "Manage source and collection runs")}
          </.link>
          <.dm_btn
            :if={!@status.source_id}
            id="wikipedia-add"
            variant="primary"
            size="sm"
            navigate={~p"/source/sources/new?kind=wikipedia"}
          >
            {dgettext("knowledge", "Add Wikipedia source")}
          </.dm_btn>
        </div>
        <p
          :if={!@status.configured}
          id="wikipedia-credentials"
          class="text-sm text-on-surface-variant [overflow-wrap:anywhere]"
        >
          {dgettext(
            "knowledge",
            "To download snapshots, set WIKIMEDIA_ENTERPRISE_USERNAME and WIKIMEDIA_ENTERPRISE_PASSWORD on the server or supply a valid WIKIMEDIA_ENTERPRISE_ACCESS_TOKEN."
          )}
        </p>
        <details :if={@status.active} class="text-sm">
          <summary class="w-fit cursor-pointer font-medium text-primary hover:underline">
            {dgettext("knowledge", "Snapshot details")}
          </summary>
          <dl class="my-3 grid grid-cols-[minmax(0,8rem)_1fr] gap-2 [overflow-wrap:anywhere]">
            <dt class="text-on-surface-variant">{dgettext("knowledge", "Active")}</dt>
            <dd id="wikipedia-active">{@status.active.version}</dd>
            <%= if @status.previous do %>
              <dt class="text-on-surface-variant">{dgettext("knowledge", "Previous")}</dt>
              <dd id="wikipedia-previous">
                {@status.previous.version}
                <p class="text-on-surface-variant">
                  {String.slice(@status.previous.date_modified, 0, 10)} · {summary(@status.previous)}
                </p>
              </dd>
            <% end %>
          </dl>
          <.dm_btn
            :if={@status.previous}
            id="wikipedia-rollback"
            variant="outline"
            size="sm"
            phx-click="rollback"
            phx-value-previous={@status.previous.id}
            data-confirm={
              dgettext("knowledge", "Switch the encyclopedia to snapshot %{version}?",
                version: @status.previous.version
              )
            }
            phx-disable-with={dgettext("knowledge", "Switching…")}
          >
            {dgettext("knowledge", "Use previous snapshot")}
          </.dm_btn>
        </details>
      </section>

      <p
        :if={@status.active && @count == 0}
        id="wikipedia-no-matches"
        class="text-sm text-on-surface-variant"
      >
        {dgettext("knowledge", "No articles found. Try another search or reset the filters.")}
      </p>
      <.dm_table
        :if={@count > 0}
        id="wikipedia-articles"
        data={@streams.articles}
        stream
        hover
        class="table-fixed"
      >
        <:col :let={article} label={dgettext("knowledge", "Article")}>
          <.link
            navigate={~p"/knowledge/wikipedia/#{article.page_id}"}
            class="font-semibold [overflow-wrap:anywhere] hover:underline"
          >
            {article.title}
          </.link>
          <p class="line-clamp-1 text-sm text-on-surface-variant">{article.abstract}</p>
        </:col>
        <:col :let={article} label={dgettext("knowledge", "Revision")} label_class="w-28">
          <span class="text-sm tabular-nums">{article.revision_id}</span>
        </:col>
      </.dm_table>
      <nav
        :if={@status.active && (@page > 1 or @more)}
        aria-label={dgettext("knowledge", "Pagination")}
        class="flex items-center justify-center gap-4 text-sm"
      >
        <.link
          :if={@page > 1}
          id="page-prev"
          patch={index_path(@query, @page - 1)}
          class="text-primary hover:underline"
        >
          {dgettext("knowledge", "Previous")}
        </.link>
        <span>{dgettext("knowledge", "Page %{page}", page: @page)}</span>
        <.link
          :if={@more}
          id="page-next"
          patch={index_path(@query, @page + 1)}
          class="text-primary hover:underline"
        >
          {dgettext("knowledge", "Next")}
        </.link>
      </nav>
    </Layouts.app>
    """
  end
end
