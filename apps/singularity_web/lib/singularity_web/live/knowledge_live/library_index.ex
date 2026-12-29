defmodule SingularityWeb.KnowledgeLive.LibraryIndex do
  use SingularityWeb, :live_view

  import SingularityWeb.ItemComponents, only: [item_path: 1, format_date: 1]

  alias Singularity.Knowledge

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: dgettext("knowledge", "Documents and articles"))
     |> stream_configure(:items, dom_id: &"library-item-#{&1.id}")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    page = parse_page(params["page"])
    {items, more?} = Knowledge.library_items(page)

    {:noreply,
     socket
     |> assign(page: page, more?: more?, empty?: items == [])
     |> stream(:items, items, reset: true)}
  end

  defp parse_page(value) when is_binary(value) and byte_size(value) <= 10 do
    case Integer.parse(value) do
      {page, ""} when page in 2..2_147_483_647 -> page
      _invalid -> 1
    end
  end

  defp parse_page(_value), do: 1
  defp library_path(1), do: ~p"/knowledge/library"
  defp library_path(page), do: ~p"/knowledge/library?#{%{page: page}}"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:knowledge} active="knowledge-library">
      <h1 class="text-2xl font-bold">{@page_title}</h1>
      <p :if={@empty?} id="library-empty" class="text-sm text-on-surface-variant">
        {dgettext("knowledge", "Save a bookmark, follow a feed or upload a document in Source.")}
      </p>
      <div :if={!@empty?} class="overflow-hidden rounded-xl border border-outline-variant">
        <.dm_table id="library-items" data={@streams.items} stream hover class="table-fixed">
          <:col :let={item} label={dgettext("knowledge", "Title")}>
            <.link
              navigate={item_path(item)}
              class="rounded font-semibold [overflow-wrap:anywhere] hover:underline focus-visible:outline-2"
            >
              {item.title}
            </.link>
            <p class="line-clamp-1 text-sm text-on-surface-variant">
              {item.summary || item.attributes["filename"] || URI.parse(item.url).host}
            </p>
          </:col>
          <:col :let={item} label={dgettext("knowledge", "Type")} label_class="w-28">
            <.dm_badge :if={item.kind == "document"} variant="secondary" soft>
              {dgettext("knowledge", "Document")}
            </.dm_badge>
            <.dm_badge :if={item.kind == "article"} variant="tertiary" soft>
              {dgettext("knowledge", "Article")}
            </.dm_badge>
          </:col>
          <:col :let={item} label={dgettext("knowledge", "Added")} label_class="w-28">
            <span class="text-sm tabular-nums">{format_date(item.first_seen_at)}</span>
          </:col>
        </.dm_table>
      </div>

      <nav
        :if={@page > 1 || @more?}
        class="flex gap-4"
        aria-label={dgettext("knowledge", "Pagination")}
      >
        <.link :if={@page > 1} patch={library_path(@page - 1)}>{dgettext("knowledge", "Previous")}</.link>
        <.link :if={@more?} patch={library_path(@page + 1)}>{dgettext("knowledge", "Next")}</.link>
      </nav>
    </Layouts.app>
    """
  end
end
