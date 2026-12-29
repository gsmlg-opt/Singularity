defmodule SingularityWeb.KnowledgeLive.BookShow do
  use SingularityWeb, :live_view

  import SingularityWeb.ItemComponents, only: [markdown: 1]

  alias Singularity.Knowledge

  @page_size 12_000

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    if connected?(socket), do: Knowledge.subscribe_book(id)
    {:ok, assign_book(socket, Knowledge.get_book!(id))}
  end

  @impl true
  def handle_info({:book_updated, book}, socket), do: {:noreply, assign_book(socket, book)}

  @impl true
  def handle_event("retry", _params, socket) do
    case Knowledge.retry_book_metadata(socket.assigns.book.id) do
      {:ok, book} ->
        {:noreply, assign_book(socket, book)}

      {:error, _reason} ->
        {:noreply,
         put_flash(socket, :error, dgettext("knowledge", "Could not queue extraction."))}
    end
  end

  def handle_event("save", %{"book" => attrs}, socket) do
    case Knowledge.edit_book(socket.assigns.book.id, attrs) do
      {:ok, book} ->
        {:noreply, push_navigate(socket, to: ~p"/knowledge/books/#{book.id}")}

      {:error, reason} ->
        error =
          case reason do
            :invalid_isbn -> dgettext("knowledge", "Enter a valid ISBN-10 or ISBN-13.")
            :invalid_title -> dgettext("knowledge", "Enter a title.")
            _ -> dgettext("knowledge", "Could not save book details.")
          end

        {:noreply, assign(socket, edit_error: error)}
    end
  end

  def handle_event("previous", _, socket) do
    {:noreply, read_page(socket, max(0, socket.assigns.page - 1))}
  end

  def handle_event("next", _, socket) do
    if socket.assigns.more?,
      do: {:noreply, read_page(socket, socket.assigns.page + 1)},
      else: {:noreply, socket}
  end

  defp assign_book(socket, book) do
    socket
    |> assign(book: book, page_title: book.title, edit_error: nil)
    |> read_page(0)
  end

  defp read_page(socket, page) do
    text = socket.assigns.book.content || ""
    sample = String.slice(text, page * @page_size, @page_size + 1)
    {excerpt, rest} = String.split_at(sample, @page_size)
    assign(socket, excerpt: excerpt, page: page, more?: rest != "")
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:knowledge} active="knowledge-books">
      <.link
        id="item-history"
        class="text-primary text-sm"
        navigate={~p"/knowledge/items/#{@book.id}/history"}
      >
        {dgettext("knowledge", "Links and history")}
      </.link>
      <div class="flex flex-wrap items-center justify-between gap-4">
        <h1 class="text-2xl font-bold [overflow-wrap:anywhere]">{@page_title}</h1>
        <div class="flex flex-wrap gap-2">
          <.dm_btn
            id="edit-book"
            variant="outline"
            command="show-modal"
            commandfor="book-details-modal"
          >
            {dgettext("knowledge", "Edit details")}
          </.dm_btn>
          <.dm_btn id="retry-book" variant="secondary" phx-click="retry">
            {dgettext("knowledge", "Extract again")}
          </.dm_btn>
          <.dm_btn variant="secondary" href={~p"/knowledge/books/#{@book.id}/download"}>
            <.dm_icon name="ui:download" class="size-4" aria-hidden="true" />
            {if @book.attributes["format"] == "pdf",
              do: dgettext("knowledge", "Download PDF"),
              else: dgettext("knowledge", "Download EPUB")}
          </.dm_btn>
        </div>
      </div>

      <div id="book-metadata-status" role="status">
        <p
          :if={@book.attributes["metadata_status"] == "pending"}
          class="text-sm text-on-surface-variant"
        >
          {dgettext("knowledge", "Extracting book details…")}
        </p>
        <p :if={@book.attributes["metadata_status"] == "failed"} class="text-sm text-error">
          {dgettext("knowledge", "Could not extract the book details.")}
        </p>
      </div>

      <div class="grid items-start gap-6 lg:grid-cols-3">
        <.dm_card class="min-w-0 lg:col-span-2">
          <h2 class="text-lg font-semibold">{dgettext("knowledge", "Book text")}</h2>
          <div id="book-content" class="max-h-[65vh] overflow-auto [overflow-wrap:anywhere]">
            <p :if={@excerpt == ""} class="text-sm text-on-surface-variant">
              {dgettext("knowledge", "No extracted text available.")}
            </p>
            <.markdown
              :if={@excerpt != "" and @book.attributes["format"] == "pdf"}
              id={"book-body-#{@page}"}
              source={@excerpt}
            />
            <p
              :if={@excerpt != "" and @book.attributes["format"] != "pdf"}
              id={"book-body-#{@page}"}
              class="whitespace-pre-wrap leading-relaxed"
            >
              {@excerpt}
            </p>
          </div>
          <nav :if={@page > 0 or @more?} class="flex flex-wrap items-center gap-3">
            <.dm_btn :if={@page > 0} phx-click="previous" variant="ghost">
              {dgettext("knowledge", "Previous")}
            </.dm_btn>
            <span class="text-sm">{dgettext("knowledge", "Section %{number}", number: @page + 1)}</span>
            <.dm_btn :if={@more?} phx-click="next" variant="ghost">
              {dgettext("knowledge", "Next")}
            </.dm_btn>
          </nav>
        </.dm_card>
        <.dm_card class="min-w-0">
          <h2 class="text-lg font-semibold">{dgettext("knowledge", "Book details")}</h2>
          <img
            :if={@book.attributes["cover"]}
            id="book-cover"
            class="mx-auto max-h-64 object-contain"
            alt={dgettext("knowledge", "Book cover")}
            src={~p"/knowledge/books/#{@book.id}/cover"}
          />
          <dl class="grid grid-cols-[max-content_minmax(0,1fr)] gap-2 text-sm [overflow-wrap:anywhere]">
            <dt :if={@book.attributes["author"]} class="text-on-surface-variant">
              {dgettext("knowledge", "Author")}
            </dt>
            <dd :if={@book.attributes["author"]}>{@book.attributes["author"]}</dd>
            <dt :if={@book.attributes["isbn"]} class="text-on-surface-variant">
              {dgettext("knowledge", "ISBN")}
            </dt>
            <dd :if={@book.attributes["isbn"]}>{@book.attributes["isbn"]}</dd>
            <dt class="text-on-surface-variant">{dgettext("knowledge", "File")}</dt>
            <dd>{@book.attributes["filename"]}</dd>
          </dl>
        </.dm_card>
      </div>

      <.dm_modal id="book-details-modal" close_label={gettext("Close")}>
        <:title>{dgettext("knowledge", "Edit book details")}</:title>
        <:body>
          <form id="book-details-form" phx-submit="save" class="space-y-4">
            <.dm_input
              id="book-title"
              name="book[title]"
              label={dgettext("knowledge", "Title")}
              value={@book.title}
              required
              maxlength="512"
            />
            <.dm_input
              id="book-author"
              name="book[author]"
              label={dgettext("knowledge", "Author")}
              value={@book.attributes["author"]}
              maxlength="512"
            />
            <.dm_input
              id="book-isbn"
              name="book[isbn]"
              label={dgettext("knowledge", "ISBN")}
              value={@book.attributes["isbn"]}
              maxlength="32"
            />
            <p :if={@edit_error} role="alert" class="text-sm text-error">{@edit_error}</p>
            <div class="flex justify-end gap-2">
              <.dm_btn type="button" variant="ghost" command="close" commandfor="book-details-modal">
                {gettext("Cancel")}
              </.dm_btn>
              <.dm_btn native_submit variant="primary">{dgettext("knowledge", "Save")}</.dm_btn>
            </div>
          </form>
        </:body>
      </.dm_modal>
    </Layouts.app>
    """
  end
end
