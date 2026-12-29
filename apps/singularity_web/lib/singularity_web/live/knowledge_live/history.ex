defmodule SingularityWeb.KnowledgeLive.History do
  use SingularityWeb, :live_view
  import SingularityWeb.ItemComponents, only: [item_path: 1, format_time: 1]
  alias Singularity.Knowledge

  @impl true
  def mount(_, _, socket) do
    {:ok, assign(socket, page_title: dgettext("knowledge", "Links and history"))}
  end

  @impl true
  def handle_params(%{"id" => id} = params, _, socket) do
    page = min(positive(params["page"]) || 1, 1_000_000)

    case positive(id) do
      nil -> {:noreply, redirect(socket, to: ~p"/knowledge")}
      id -> {:noreply, load(socket, id, page)}
    end
  end

  defp positive(s) when is_binary(s) and byte_size(s) <= 19 do
    case Integer.parse(s) do
      {n, ""} when n in 1..9_223_372_036_854_775_807 -> n
      _ -> nil
    end
  end

  defp positive(_), do: nil

  defp load(socket, id, page) do
    assign(socket,
      history: Knowledge.history!(id, page),
      page: page,
      query: "",
      matches: [],
      preview: nil
    )
  end

  @impl true
  def handle_event("search", %{"q" => q}, socket) when is_binary(q) do
    q = q |> String.replace(<<0>>, "") |> String.trim() |> String.slice(0, 256)
    {matches, _} = Knowledge.search_items(q, 1, 11, :lexical)
    history = socket.assigns.history
    skip = [history.item.id | for(l <- history.links, l.outgoing, do: l.item.id)]
    matches = matches |> Enum.reject(&(&1.id in skip)) |> Enum.take(10)
    {:noreply, assign(socket, query: q, matches: matches)}
  end

  def handle_event("preview", %{"id" => value}, socket) do
    version = Knowledge.item_version(socket.assigns.history.item.id, positive(value))
    {:noreply, assign(socket, preview: version)}
  end

  def handle_event(event, %{"id" => value}, socket) when event in ~w(link unlink restore) do
    item = socket.assigns.history.item
    target = positive(value)

    result =
      case event do
        "link" -> Knowledge.link_items(item.id, target)
        "unlink" -> Knowledge.unlink_item(item.id, target)
        "restore" -> Knowledge.restore_version(item.id, target, item.revision)
      end

    socket = load(socket, item.id, socket.assigns.page)

    case result do
      {:error, :stale} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("knowledge", "This item changed. Review the new version before restoring.")
         )}

      {:error, :unchanged} ->
        {:noreply,
         put_flash(socket, :info, dgettext("knowledge", "This version matches the current text."))}

      {:error, _} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("knowledge", "The requested change could not be applied.")
         )}

      _ ->
        {:noreply, put_flash(socket, :info, dgettext("knowledge", "Changes saved."))}
    end
  end

  defp sections(v) do
    [
      {dgettext("knowledge", "Title"), v.title},
      {dgettext("knowledge", "Author"), v.author},
      {dgettext("knowledge", "ISBN"), v.isbn},
      {dgettext("knowledge", "Summary"), v.summary},
      {dgettext("knowledge", "Instruction"), v.instruction},
      {dgettext("knowledge", "README"), v.readme},
      {dgettext("knowledge", "Full text"), v.content}
    ]
    |> Enum.reject(fn {_, s} -> is_nil(s) end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:knowledge} active="knowledge-all">
      <header class="space-y-2">
        <.link navigate={item_path(@history.item)} class="text-primary break-all">{@history.item.title}</.link>
        <h1 class="text-2xl font-bold">{@page_title}</h1>
        <p id="current-version">
          {dgettext("knowledge", "Current version %{revision}", revision: @history.item.revision)}
        </p>
      </header>
      <section class="space-y-3">
        <h2 class="text-lg font-semibold">{dgettext("knowledge", "Related items")}</h2>
        <p class="text-sm text-on-surface-variant">
          {dgettext(
            "knowledge",
            "Linking keeps both items in your library, even after the link is removed."
          )}
        </p>
        <form id="find-related" phx-submit="search" class="flex gap-2">
          <.dm_input
            id="find-related-query"
            type="search"
            name="q"
            value={@query}
            maxlength="256"
            aria-label={dgettext("knowledge", "Find items to link")}
            placeholder={dgettext("knowledge", "Find items to link")}
          />
          <.dm_btn native_submit variant="primary">{dgettext("knowledge", "Search")}</.dm_btn>
        </form>
        <p :if={@query != "" and @matches == []} role="status">
          {dgettext("knowledge", "No new matches. Try a more specific search.")}
        </p>
        <.dm_table :if={@matches != []} id="link-matches" data={@matches} hover>
          <:col :let={item} label={dgettext("knowledge", "Match")}>
            <.link navigate={item_path(item)} class="text-primary break-all">{item.title}</.link>
          </:col>
          <:col :let={item} label={dgettext("knowledge", "Actions")} label_class="text-right">
            <.row_actions>
              <.row_action
                id={"link-#{item.id}"}
                icon="link-plus"
                label={dgettext("knowledge", "Link item")}
                phx-click="link"
                phx-value-id={item.id}
              />
            </.row_actions>
          </:col>
        </.dm_table>
        <p :if={@history.links == []} class="text-sm text-on-surface-variant">
          {dgettext("knowledge", "No related items yet.")}
        </p>
        <.dm_table :if={@history.links != []} id="item-links" data={@history.links} hover>
          <:col :let={edge} label={dgettext("knowledge", "Direction")}>
            {if edge.outgoing,
              do: dgettext("knowledge", "Links to"),
              else: dgettext("knowledge", "Linked from")}
          </:col>
          <:col :let={edge} label={dgettext("knowledge", "Item")}>
            <.link navigate={item_path(edge.item)} class="text-primary break-all">{edge.item.title}</.link>
          </:col>
          <:col :let={edge} label={dgettext("knowledge", "Actions")} label_class="text-right">
            <.row_actions>
              <.row_action
                id={"unlink-#{edge.id}"}
                icon="link-off"
                label={dgettext("knowledge", "Remove link")}
                phx-click="unlink"
                phx-value-id={edge.id}
                destructive
                data-confirm={dgettext("knowledge", "Remove the link between these items?")}
              />
            </.row_actions>
          </:col>
        </.dm_table>
      </section>

      <section class="space-y-3">
        <h2 class="text-lg font-semibold">{dgettext("knowledge", "Previous versions")}</h2>
        <p :if={@history.versions == []} class="text-sm text-on-surface-variant">
          {dgettext("knowledge", "There are no older versions on this page.")}
        </p>
        <.dm_table :if={@history.versions != []} id="item-versions" data={@history.versions} hover>
          <:col :let={v} label={dgettext("knowledge", "Version")}>{v.revision}</:col>
          <:col :let={v} label={dgettext("knowledge", "Title")}>{v.title}</:col>
          <:col :let={v} label={dgettext("knowledge", "Archived")}>{format_time(v.inserted_at)}</:col>
          <:col :let={v} label={dgettext("knowledge", "Actions")} label_class="text-right">
            <.row_actions>
              <.row_action
                id={"preview-#{v.revision}"}
                icon="eye-outline"
                label={dgettext("knowledge", "Preview version")}
                phx-click="preview"
                phx-value-id={v.revision}
              />
            </.row_actions>
          </:col>
        </.dm_table>
        <nav class="flex gap-4">
          <.link
            :if={@page > 1}
            class="text-primary"
            patch={~p"/knowledge/items/#{@history.item.id}/history?page=#{@page - 1}"}
          >{dgettext("knowledge", "Previous")}</.link>
          <.link
            :if={@history.more}
            class="text-primary"
            patch={~p"/knowledge/items/#{@history.item.id}/history?page=#{@page + 1}"}
          >{dgettext("knowledge", "Next")}</.link>
        </nav>
        <.dm_card :if={@preview} id="version-preview">
          <h3 class="text-lg font-semibold">
            {dgettext("knowledge", "Version %{revision}", revision: @preview.revision)}
          </h3>
          <p class="text-sm text-on-surface-variant">
            {dgettext(
              "knowledge",
              "Preview shows up to 4,000 characters per field. Restore applies the entire version."
            )}
          </p>
          <div :for={{heading, text} <- sections(@preview)} class="space-y-2">
            <h4 class="font-medium">{heading}</h4>
            <pre class="whitespace-pre-wrap break-all">{String.slice(text,0,4000)}</pre>
          </div>
          <.dm_btn
            variant="outline"
            id="restore-version"
            phx-click="restore"
            phx-value-id={@preview.revision}
            data-confirm={
              dgettext(
                "knowledge",
                "Restore this text as a new version? The current version will remain available."
              )
            }
          >
            {dgettext("knowledge", "Restore version")}
          </.dm_btn>
        </.dm_card>
      </section>
    </Layouts.app>
    """
  end
end
