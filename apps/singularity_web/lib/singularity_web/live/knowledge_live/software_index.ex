defmodule SingularityWeb.KnowledgeLive.SoftwareIndex do
  use SingularityWeb, :live_view

  import SingularityWeb.ItemComponents
  import SingularityWeb.KnowledgeSearch
  alias Singularity.{Collection, Knowledge}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Collection.subscribe()

    {:ok,
     socket
     |> assign(page_title: dgettext("knowledge", "Software records"))
     |> stream_configure(:records, dom_id: &"record-#{&1.id}")}
  end

  @impl true
  def handle_params(params, _uri, socket),
    do: {:noreply, socket |> assign(filters: filters(params)) |> load()}

  @impl true
  def handle_event("filter", %{"filters" => params}, socket),
    do: {:noreply, push_patch(socket, to: software_path(filters(params), 1))}

  @impl true
  def handle_info({:fetch_run, %{status: "ok"}}, socket), do: {:noreply, load(socket)}
  def handle_info({:fetch_run, _}, socket), do: {:noreply, socket}

  defp load(%{assigns: %{filters: f}} = socket) do
    {items, more} = Knowledge.software_items(f, f.kind, f.page)

    socket
    |> stream(:records, items, reset: true)
    |> assign(more: more, count: length(items))
  end

  defp filters(params) do
    %{
      q: query(params["q"]),
      kind: if(params["kind"] in software_kinds(), do: params["kind"], else: ""),
      provider:
        if(List.keymember?(software_providers(), params["provider"], 0),
          do: params["provider"],
          else: ""
        ),
      page: page(params["page"])
    }
  end

  defp query(value) when is_binary(value) and byte_size(value) <= 1024,
    do: value |> String.replace(<<0>>, "") |> String.trim() |> String.slice(0, 256)

  defp query(_), do: ""

  defp page(value) when is_binary(value) and byte_size(value) <= 10 do
    case Integer.parse(value) do
      {number, ""} when number in 1..2_147_483_647 -> number
      _ -> 1
    end
  end

  defp page(_), do: 1

  defp software_path(filters, page) do
    params =
      filters
      |> Map.put(:page, page)
      |> Map.reject(fn {_field, value} -> value in [1, ""] end)

    if params == %{}, do: ~p"/knowledge/software", else: ~p"/knowledge/software?#{params}"
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:knowledge} active="knowledge-software">
      <.search_toolbar
        id="software-filters"
        title={@page_title}
        icon="package-variant"
        count_id="record-count"
        count_text={
          dngettext(
            "knowledge",
            "%{count} record on this page",
            "%{count} records on this page",
            @count
          )
        }
        query={@filters.q}
        placeholder={dgettext("knowledge", "Name, repository or summary")}
        reset_path={if @filters != filters(%{}), do: ~p"/knowledge/software"}
      >
        <:filters>
          <.dm_select
            id="filter-kind"
            size="sm"
            name="filters[kind]"
            label={dgettext("knowledge", "Type")}
            value={@filters.kind}
            options={[
              {"", dgettext("knowledge", "All types")}
              | Enum.map(software_kinds(), &{&1, software_label(&1)})
            ]}
          />
          <.dm_select
            id="filter-provider"
            size="sm"
            name="filters[provider]"
            label={dgettext("knowledge", "Registry or host")}
            value={@filters.provider}
            options={[{"", dgettext("knowledge", "All")} | software_providers()]}
          />
        </:filters>
      </.search_toolbar>

      <p :if={@count == 0} id="records-empty" class="text-sm text-on-surface-variant">
        {dgettext("knowledge", "No matching software records.")}
        <.link class="text-primary" navigate={~p"/source/sources/new"}>
          {dgettext("knowledge", "Add a source")}
        </.link>
      </p>
      <.dm_table
        :if={@count > 0}
        id="software-records"
        data={@streams.records}
        stream
        hover
        class="table-fixed"
      >
        <:col :let={item} label={dgettext("knowledge", "Name")}>
          <.link
            navigate={item_path(item)}
            class="font-semibold [overflow-wrap:anywhere] hover:underline"
          >
            {item.title}
          </.link>
          <p class="line-clamp-1 text-sm text-on-surface-variant">
            {item.attributes["path"] || item.summary}
          </p>
        </:col>
        <:col :let={item} label={dgettext("knowledge", "Type")} label_class="w-28">
          <.dm_badge variant="secondary" soft>{software_label(item.kind)}</.dm_badge>
        </:col>
        <:col :let={item} label={dgettext("knowledge", "Source")} label_class="w-28">
          {software_origin(item)}
          <p class="line-clamp-1 text-xs text-on-surface-variant [overflow-wrap:anywhere]">
            {item.attributes["version"] || item.attributes["tag"] || item.attributes["state"]}
          </p>
        </:col>
        <:col :let={item} label={dgettext("knowledge", "Added")} label_class="w-28">
          <span class="text-sm tabular-nums">{format_date(item.first_seen_at)}</span>
        </:col>
      </.dm_table>

      <nav
        :if={@filters.page > 1 or @more}
        class="flex gap-3"
        aria-label={dgettext("knowledge", "Pagination")}
      >
        <.link
          :if={@filters.page > 1}
          id="page-prev"
          patch={software_path(@filters, @filters.page - 1)}
        >
          {dgettext("knowledge", "Previous")}
        </.link>
        <.link :if={@more} id="page-next" patch={software_path(@filters, @filters.page + 1)}>
          {dgettext("knowledge", "Next")}
        </.link>
      </nav>
    </Layouts.app>
    """
  end
end
