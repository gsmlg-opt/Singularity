defmodule SingularityWeb.KnowledgeLive.WikipediaShow do
  use SingularityWeb, :live_view

  alias Singularity.Knowledge
  alias SingularityWeb.Outbound
  import SingularityWeb.ItemComponents, only: [format_date: 1]

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    article = Knowledge.wikipedia_article!(id)
    sections = Enum.with_index(article.sections, 1)
    payload = article.payload

    {:ok,
     assign(socket,
       page_title: article.title,
       article: Map.take(article, [:page_id, :revision_id, :title, :version, :qid]),
       introduction: introduction(article),
       sections: sections,
       contents: for({%{title: title}, n} <- sections, title != "", do: {title, n}),
       references: Enum.reject(article.references, &(&1.label == "")),
       licenses: licenses(payload["license"]),
       modified:
         if(is_binary(payload["date_modified"]), do: format_date(payload["date_modified"])),
       facts: facts(payload["infoboxes"]),
       tables: tables(payload["tables"]),
       table: 1
     )}
  end

  defp introduction(%{sections: [], body: body}), do: body
  defp introduction(%{sections: [%{text: text} | _], abstract: text}), do: ""
  defp introduction(article), do: article.abstract

  defp web?(url) do
    Outbound.web?(url) and match?({:ok, %URI{userinfo: nil}}, URI.new(url))
  end

  defp licenses(licenses) when is_list(licenses) do
    for %{"identifier" => name} = license <- licenses, is_binary(name) do
      {name, license["url"]}
    end
  end

  defp licenses(_), do: []

  defp facts(parts) when is_list(parts), do: Enum.flat_map(parts, &facts/1)

  defp facts(%{"type" => "field", "name" => name, "value" => value})
       when is_binary(name) and is_binary(value) and name != "" and value != "",
       do: [{name, value}]

  defp facts(%{"has_parts" => parts}), do: facts(parts)
  defp facts(_), do: []

  # Show one table at a time. Keep ragged cells together so multi-row headers
  # and rows spanning more than one column do not lose text or shift data.
  defp tables(tables) when is_list(tables) do
    for %{"rows" => [_ | _] = rows} = table <- tables,
        cells = table_rows(rows),
        cells != [] do
      %{headers: table_rows(table["headers"]), rows: cells}
    end
  end

  defp tables(_), do: []

  defp table_rows(rows) when is_list(rows) do
    for row <- rows, is_list(row), row != [] do
      Enum.map_join(row, " · ", fn
        %{"value" => value} when is_binary(value) or is_number(value) -> to_string(value)
        _ -> "—"
      end)
    end
  end

  defp table_rows(_), do: []

  @impl true
  def handle_event("table", %{"number" => number}, socket)
      when is_binary(number) and byte_size(number) <= 8 do
    case Integer.parse(number) do
      {n, ""} when n > 0 and n <= length(socket.assigns.tables) ->
        {:noreply, assign(socket, table: n)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("table", _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:knowledge} active="knowledge-wikipedia">
      <.link
        navigate={~p"/knowledge/wikipedia"}
        class="inline-flex items-center gap-2 text-primary text-sm hover:underline"
      >
        <.dm_icon name="ui:arrow-left" class="size-4" aria-hidden="true" />
        {dgettext("knowledge", "English Wikipedia")}
      </.link>
      <header id="wikipedia-header" class="space-y-3 [overflow-wrap:anywhere]">
        <h1 class="text-2xl font-bold">{@page_title}</h1>
        <div class="flex flex-wrap items-center gap-3 text-sm text-on-surface-variant">
          <span>{dgettext("knowledge", "By Wikipedia contributors")}</span>
          <span :if={@modified}>{dgettext("knowledge", "Updated %{date}", date: @modified)}</span>
          <.external_link
            id="wikipedia-original"
            href={"https://en.wikipedia.org/w/index.php?oldid=#{@article.revision_id}"}
            class="text-primary hover:underline"
          >
            {dgettext("knowledge", "Original revision %{revision}", revision: @article.revision_id)}
            <.dm_icon name="ui:external-link" class="size-4 inline" aria-hidden="true" />
          </.external_link>
        </div>
      </header>

      <div class="grid items-start gap-6 lg:grid-cols-[minmax(0,1fr)_minmax(0,3fr)]">
        <aside class="min-w-0 space-y-6 lg:sticky lg:top-24 lg:max-h-[75vh] lg:overflow-auto">
          <nav
            aria-label={dgettext("knowledge", "Contents")}
            class="max-h-52 overflow-auto space-y-3 lg:max-h-none"
          >
            <h2 class="text-lg font-semibold">{dgettext("knowledge", "Contents")}</h2>
            <div class="grid gap-2 border-l border-outline-variant pl-3 text-sm text-primary [overflow-wrap:anywhere]">
              <a :for={{title, n} <- @contents} href={"#section-#{n}"} class="hover:underline">{title}</a>
              <a :if={@tables != []} href="#article-tables" class="hover:underline">{dgettext(
                "knowledge",
                "Tables"
              )}</a>
              <a :if={@references != []} href="#article-references" class="hover:underline">{dgettext(
                "knowledge",
                "References"
              )}</a>
              <a href="#article-source" class="hover:underline">{dgettext(
                "knowledge",
                "Source and license"
              )}</a>
            </div>
          </nav>
          <details :if={@facts != []} id="wikipedia-facts" class="text-sm">
            <summary class="cursor-pointer font-medium text-primary">
              {dgettext("knowledge", "Article facts")}
            </summary>
            <dl class="mt-3 grid gap-3 [overflow-wrap:anywhere]">
              <div :for={{field, value} <- @facts}>
                <dt class="text-on-surface-variant">{field}</dt>
                <dd>{value}</dd>
              </div>
            </dl>
          </details>
        </aside>

        <article
          id="wikipedia-article"
          lang="en"
          class="min-w-0 max-w-prose space-y-6 [overflow-wrap:anywhere]"
        >
          <p :if={@introduction != ""} class="text-base leading-relaxed whitespace-pre-wrap">
            {@introduction}
          </p>
          <section :for={{section, n} <- @sections} id={"section-#{n}"} class="space-y-3 scroll-mt-32">
            <h2 :if={section.title != ""} class="text-lg font-semibold">{section.title}</h2>
            <p :if={section.text != ""} class="text-base leading-relaxed whitespace-pre-wrap">
              {section.text}
            </p>
          </section>
          <p :if={@introduction == "" && @sections == []} class="text-sm text-on-surface-variant">
            {dgettext(
              "knowledge",
              "This snapshot has no article text. Open the original revision to read it."
            )}
          </p>

          <section :if={@tables != []} id="article-tables" class="space-y-3 scroll-mt-32">
            <h2 class="text-lg font-semibold">{dgettext("knowledge", "Tables")}</h2>
            <form :if={length(@tables) > 1} phx-change="table" id="wikipedia-table-picker">
              <.dm_select
                id="table-number"
                name="number"
                label={dgettext("knowledge", "Choose a table")}
                value={@table}
                options={
                  for n <- 1..length(@tables),
                      do: {n, dgettext("knowledge", "Table %{number}", number: n)}
                }
              />
            </form>
            <div class="max-h-96 overflow-auto">
              <.dm_table
                id="wikipedia-table"
                data={Enum.at(@tables, @table - 1).rows}
                hover
                class="table-fixed"
              >
                <:col :let={row} label={table_heading(Enum.at(@tables, @table - 1))}>
                  {row}
                </:col>
              </.dm_table>
            </div>
          </section>

          <section :if={@references != []} id="article-references" class="space-y-3 scroll-mt-32">
            <h2 class="text-lg font-semibold">{dgettext("knowledge", "References")}</h2>
            <div class="max-h-96 overflow-auto">
              <.dm_table id="wikipedia-references" data={@references} hover class="table-fixed">
                <:col :let={ref} label={dgettext("knowledge", "Citation")}>
                  <%= if web?(ref.url) do %>
                    <.external_link href={ref.url} class="text-primary hover:underline">{ref.label}</.external_link>
                  <% else %>
                    {ref.label}
                  <% end %>
                </:col>
              </.dm_table>
            </div>
          </section>

          <footer
            id="article-source"
            class="space-y-3 border-t border-outline-variant pt-4 text-sm scroll-mt-32"
          >
            <h2 class="text-lg font-semibold">{dgettext("knowledge", "Source and license")}</h2>
            <p>
              {dgettext(
                "knowledge",
                "Text adapted from English Wikipedia via Wikimedia Enterprise Structured Contents."
              )}
            </p>
            <div class="flex flex-wrap gap-3">
              <.external_link
                href={"https://en.wikipedia.org/w/index.php?curid=#{@article.page_id}&action=history"}
                class="text-primary hover:underline"
              >
                {dgettext("knowledge", "Contributors and history")}
              </.external_link>
              <.external_link
                :if={@article.qid}
                href={"https://www.wikidata.org/wiki/#{@article.qid}"}
                class="text-primary hover:underline"
              >
                {@article.qid}
              </.external_link>
              <%= for {name, url} <- @licenses do %>
                <%= if web?(url) do %>
                  <.external_link href={url} class="text-primary hover:underline">{name}</.external_link>
                <% else %>
                  <span>{name}</span>
                <% end %>
              <% end %>
            </div>
            <p class="text-xs text-on-surface-variant">
              {dgettext("knowledge", "Page ID %{id} · Snapshot %{version}",
                id: @article.page_id,
                version: @article.version
              )}
            </p>
          </footer>
        </article>
      </div>
    </Layouts.app>
    """
  end

  defp table_heading(%{headers: []}), do: dgettext("knowledge", "Row")
  defp table_heading(%{headers: headers}), do: Enum.join(headers, " / ")
end
