defmodule SingularityWeb.SourceLive.LibraryForm do
  use SingularityWeb, :live_view

  import SingularityWeb.ItemComponents, only: [item_path: 1]

  alias Singularity.Knowledge

  @impl true
  def mount(_params, _session, socket) do
    socket = assign(socket, error: nil, url: "")

    case socket.assigns.live_action do
      :bookmark ->
        {:ok, assign(socket, page_title: dgettext("source", "Add bookmark"))}

      :document ->
        limit = Knowledge.document_upload_limit()
        extensions = Knowledge.document_extensions()

        {:ok,
         socket
         |> assign(
           page_title: dgettext("source", "Add document"),
           extensions: Enum.join(extensions, ", "),
           max_mib: div(limit, 1024 * 1024)
         )
         |> allow_upload(:document, accept: extensions, max_entries: 1, max_file_size: limit)}
    end
  end

  @impl true
  def handle_event("bookmark", %{"url" => url}, %{assigns: %{live_action: :bookmark}} = socket) do
    {:noreply, finish(assign(socket, url: url), Knowledge.bookmark(url))}
  end

  def handle_event("validate", _params, socket), do: {:noreply, assign(socket, error: nil)}

  def handle_event("remove", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :document, ref)}

  def handle_event("upload", _params, %{assigns: %{live_action: :document}} = socket) do
    case uploaded_entries(socket, :document) do
      {[_entry], []} ->
        [outcome] =
          consume_uploaded_entries(socket, :document, fn %{path: path}, entry ->
            {:ok, Knowledge.upload_document(path, entry.client_name)}
          end)

        {:noreply, finish(socket, outcome)}

      _ ->
        {:noreply, assign(socket, error: dgettext("source", "Choose a document to upload."))}
    end
  end

  defp finish(socket, {:ok, item}), do: push_navigate(socket, to: item_path(item))

  defp finish(socket, {:error, :invalid_url}),
    do:
      assign(socket,
        error:
          dgettext(
            "source",
            "Use an HTTP or HTTPS address on its default port, without credentials."
          )
      )

  defp finish(socket, {:error, _}),
    do: assign(socket, error: dgettext("source", "Could not save this item. Try again."))

  defp upload_message(:too_large), do: dgettext("source", "This document exceeds the size limit.")
  defp upload_message(:too_many_files), do: dgettext("source", "Choose one document at a time.")
  defp upload_message(_), do: dgettext("source", "Use one of the supported document formats.")

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:source} active="source-manual">
      <h1 class="text-2xl font-bold">{@page_title}</h1>

      <form
        :if={@live_action == :bookmark}
        id="bookmark-form"
        phx-submit="bookmark"
        class="max-w-lg space-y-6"
      >
        <.dm_input
          type="url"
          name="url"
          id="bookmark-url"
          value={@url}
          label={dgettext("source", "Page URL")}
          required
          maxlength="4096"
        />
        <p class="text-sm text-on-surface-variant">
          {dgettext(
            "source",
            "Only sites listed in WEB_CONTENT_HOSTS are fetched. Other addresses are saved as links."
          )}
        </p>
        <.dm_btn variant="primary" native_submit>{dgettext("source", "Save bookmark")}</.dm_btn>
      </form>

      <form
        :if={@live_action == :document}
        id="document-form"
        phx-change="validate"
        phx-submit="upload"
        class="max-w-lg space-y-6"
      >
        <div class="space-y-2">
          <label for={@uploads.document.ref} class="label">{dgettext("source", "Document")}</label>
          <.live_file_input
            upload={@uploads.document}
            class="input file-upload w-full"
            aria-describedby="document-hint"
          />
          <p id="document-hint" class="text-sm text-on-surface-variant">
            {dgettext("source", "Up to %{size} MiB. Supported extensions include %{extensions}.",
              size: @max_mib,
              extensions: @extensions
            )}
          </p>
          <p :for={error <- upload_errors(@uploads.document)} class="text-sm text-error" role="alert">
            {upload_message(error)}
          </p>
        </div>
        <div :for={entry <- @uploads.document.entries} class="space-y-2">
          <div class="flex items-center gap-4">
            <span class="min-w-0 truncate text-sm">{entry.client_name}</span>
            <.dm_btn
              type="button"
              variant="ghost"
              size="sm"
              phx-click="remove"
              phx-value-ref={entry.ref}
            >
              {dgettext("source", "Remove file")}
            </.dm_btn>
          </div>
          <progress
            :if={entry.progress > 0}
            value={entry.progress}
            max="100"
            class="progress w-full"
            aria-label={dgettext("source", "Upload progress")}
          />
          <p
            :for={error <- upload_errors(@uploads.document, entry)}
            class="text-sm text-error"
            role="alert"
          >
            {upload_message(error)}
          </p>
        </div>
        <.dm_btn variant="primary" native_submit phx-disable-with={dgettext("source", "Uploading…")}>
          {dgettext("source", "Upload document")}
        </.dm_btn>
      </form>
      <p :if={@error} id="library-form-error" class="text-sm text-error" role="alert">{@error}</p>
      <.dm_btn variant="ghost" navigate={~p"/source/manual"}>{gettext("Cancel")}</.dm_btn>
    </Layouts.app>
    """
  end
end
