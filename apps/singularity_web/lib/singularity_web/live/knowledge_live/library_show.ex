defmodule SingularityWeb.KnowledgeLive.LibraryShow do
  use SingularityWeb, :live_view

  import SingularityWeb.ItemComponents, only: [markdown: 1, format_time: 1]

  alias Singularity.Knowledge

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    if connected?(socket), do: Knowledge.subscribe_library_item(id)
    {:ok, load(socket, id)}
  end

  @impl true
  def handle_info({:library_updated, id}, socket), do: {:noreply, load(socket, id)}

  defp load(socket, id) do
    item = Knowledge.library_item!(id)

    assign(socket,
      item: item,
      sources: Knowledge.list_item_sources(item.id),
      page_title: item.title
    )
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    case Knowledge.refresh_library_item(socket.assigns.item.id) do
      {:ok, item} ->
        {:noreply, assign(socket, item: item)}

      {:error, :host_not_allowed} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("knowledge", "The page host is not in WEB_CONTENT_HOSTS.")
         )}

      {:error, _} ->
        {:noreply,
         put_flash(socket, :error, dgettext("knowledge", "Could not start extraction."))}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:knowledge} active="knowledge-library">
      <.link
        id="item-history"
        class="text-primary text-sm"
        navigate={~p"/knowledge/items/#{@item.id}/history"}
      >
        {dgettext("knowledge", "Links and history")}
      </.link>
      <header class="flex flex-wrap items-center justify-between gap-4">
        <h1 class="min-w-0 text-2xl font-bold [overflow-wrap:anywhere]">{@item.title}</h1>
        <div class="flex flex-wrap gap-3">
          <.dm_btn
            :if={@item.kind == "document"}
            id="document-download"
            variant="outline"
            href={~p"/knowledge/library/#{@item.id}/download"}
          >
            {dgettext("knowledge", "Download original")}
          </.dm_btn>
          <.dm_btn id="library-refresh" variant="secondary" phx-click="refresh">
            {dgettext("knowledge", "Refresh text")}
          </.dm_btn>
        </div>
      </header>
      <.external_link :if={@item.kind == "article"} href={@item.url} class="break-all text-primary">
        {@item.url}
      </.external_link>
      <p :if={@item.summary} class="text-sm text-on-surface-variant">{@item.summary}</p>

      <div role="status" id="library-status" class="text-sm text-on-surface-variant">
        <p :if={@item.attributes["extraction_status"] == "pending"}>
          {dgettext("knowledge", "Extracting text…")}
        </p>
        <p :if={@item.attributes["extraction_status"] == "link_only"}>
          {dgettext(
            "knowledge",
            "Link saved. Add this host to WEB_CONTENT_HOSTS before refreshing the text."
          )}
        </p>
        <p :if={@item.attributes["extraction_status"] == "failed"} class="text-error">
          {dgettext("knowledge", "Extraction failed. You can retry using Refresh text.")}
        </p>
        <p :if={@item.content_updated_at}>
          {dgettext("knowledge", "Text updated %{time}", time: format_time(@item.content_updated_at))}
        </p>
      </div>

      <.dm_card :if={@item.content} id="library-content">
        <h2 class="text-lg font-semibold">{dgettext("knowledge", "Full text")}</h2>
        <div class="max-h-[48rem] overflow-y-auto pr-2 [overflow-wrap:anywhere]">
          <.markdown :if={@item.kind == "document"} id="document-body" source={@item.content} />
          <p :if={@item.kind == "article"} id="article-body" class="whitespace-pre-wrap">
            {@item.content}
          </p>
        </div>
      </.dm_card>

      <section :if={@sources != []} class="space-y-3">
        <h2 class="text-lg font-semibold">{dgettext("knowledge", "Sources")}</h2>
        <.dm_table id="library-sources" data={@sources} hover>
          <:col :let={source} label={dgettext("knowledge", "Source")}>
            <.link
              :if={source.source}
              navigate={~p"/source/sources/#{source.source.id}"}
              class="text-primary"
            >
              {source.source.name}
            </.link>
            <span :if={!source.source}>{dgettext("knowledge", "Added manually")}</span>
          </:col>
          <:col :let={source} label={dgettext("knowledge", "Added")}>
            {format_time(source.added_at)}
          </:col>
        </.dm_table>
      </section>
    </Layouts.app>
    """
  end
end
