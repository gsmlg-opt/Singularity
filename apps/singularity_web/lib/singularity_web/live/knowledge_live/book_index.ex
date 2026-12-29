defmodule SingularityWeb.KnowledgeLive.BookIndex do
  use SingularityWeb, :live_view

  import SingularityWeb.ItemComponents, only: [item_path: 1, format_date: 1]

  alias Singularity.Knowledge

  @per_page 30

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: dgettext("knowledge", "Published books"))
     |> stream_configure(:books, dom_id: &"book-#{&1.id}")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    page = parse_page(params["page"])
    query = normalize_query(params["q"])
    {books, more?} = Knowledge.list_books(page, @per_page, query)

    {:noreply,
     socket
     |> assign(page: page, query: query, more?: more?, empty?: books == [])
     |> stream(:books, books, reset: true)}
  end

  @impl true
  def handle_event("filter", %{"q" => query}, socket) do
    {:noreply, push_patch(socket, to: books_path(1, normalize_query(query)))}
  end

  defp normalize_query(query) when is_binary(query),
    do: query |> String.replace(<<0>>, "") |> String.trim() |> String.slice(0, 256)

  defp normalize_query(_), do: ""

  defp parse_page(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page in 2..2_147_483_647 -> page
      _invalid -> 1
    end
  end

  defp parse_page(_value), do: 1

  defp books_path(1, ""), do: ~p"/knowledge/books"
  defp books_path(page, query), do: ~p"/knowledge/books?#{%{page: page, q: query}}"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:knowledge} active="knowledge-books">
      <h1 class="text-2xl font-bold">{@page_title}</h1>

      <form id="book-search" phx-submit="filter" class="flex flex-wrap items-end gap-3">
        <div class="min-w-0 flex-1">
          <.dm_input
            id="book-query"
            name="q"
            label={dgettext("knowledge", "Title, author or ISBN")}
            type="search"
            value={@query}
            maxlength="256"
          />
        </div>
        <.dm_btn native_submit variant="primary">{dgettext("knowledge", "Search")}</.dm_btn>
        <.dm_btn :if={@query != ""} variant="ghost" patch={~p"/knowledge/books"}>
          {dgettext("knowledge", "Reset")}
        </.dm_btn>
      </form>

      <p :if={@empty?} id="books-empty" class="text-sm text-on-surface-variant">
        {dgettext("knowledge", "No books to show.")}
      </p>
      <div :if={!@empty?} class="overflow-hidden rounded-xl border border-outline-variant">
        <.dm_table id="books" data={@streams.books} stream hover class="table-fixed">
          <:col :let={book} label={dgettext("knowledge", "Book")}>
            <.link
              navigate={item_path(book)}
              class="rounded font-semibold [overflow-wrap:anywhere] hover:underline focus-visible:outline-2"
            >
              <img
                :if={book.attributes["cover"]}
                src={~p"/knowledge/books/#{book.id}/cover"}
                alt=""
                class="float-left mr-3 h-16 w-12 object-contain"
                loading="lazy"
              />
              {book.title}
            </.link>
            <p :if={book.attributes["author"]} class="line-clamp-1 text-sm text-on-surface-variant">
              {book.attributes["author"]}
            </p>
          </:col>
          <:col :let={book} label={dgettext("knowledge", "Format")} label_class="w-20">
            <.dm_badge variant="tertiary" soft>
              {String.upcase(book.attributes["format"] || "epub")}
            </.dm_badge>
          </:col>
          <:col :let={book} label={dgettext("knowledge", "Added")} label_class="w-32">
            <span class="text-sm tabular-nums">{format_date(book.first_seen_at)}</span>
          </:col>
        </.dm_table>
      </div>

      <nav
        :if={@page > 1 || @more?}
        class="flex gap-4"
        aria-label={dgettext("knowledge", "Pagination")}
      >
        <.link :if={@page > 1} patch={books_path(@page - 1, @query)}>{dgettext(
          "knowledge",
          "Previous"
        )}</.link>
        <.link :if={@more?} patch={books_path(@page + 1, @query)}>{dgettext("knowledge", "Next")}</.link>
      </nav>
    </Layouts.app>
    """
  end
end
