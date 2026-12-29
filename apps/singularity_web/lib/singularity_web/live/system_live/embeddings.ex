defmodule SingularityWeb.SystemLive.Embeddings do
  use SingularityWeb, :live_view
  alias Singularity.Knowledge

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: dgettext("system", "Embeddings"), testing: nil, error: nil)
     |> load()}
  end

  defp load(socket) do
    status = Knowledge.embedding_status()

    assign(socket,
      status: status,
      form: to_form(%{"provider" => List.first(status.providers)}, as: :profile)
    )
  end

  @impl true
  def handle_event("refresh", _, socket), do: {:noreply, load(socket)}

  def handle_event("save", %{"profile" => attrs}, socket) do
    case Knowledge.save_embedding_profile(attrs) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, dgettext("system", "Profile saved. Test it before activation."))
         |> push_navigate(to: ~p"/system/embeddings")}

      {:error, reason} ->
        {:noreply, assign(socket, error: message(reason))}
    end
  end

  def handle_event("test", %{"id" => id}, %{assigns: %{testing: nil}} = socket) do
    {:noreply,
     socket
     |> clear_flash()
     |> assign(testing: id)
     |> start_async(:probe, fn -> Knowledge.test_embedding_profile(id) end)}
  end

  def handle_event("test", _, socket), do: {:noreply, socket}

  def handle_event(event, %{"id" => id}, socket) when event in ~w(activate remove rebuild) do
    action =
      case event do
        "activate" -> Knowledge.activate_embedding_profile(id)
        "remove" -> Knowledge.remove_embedding_profile(id)
        "rebuild" -> Knowledge.reindex_embeddings(id)
      end

    socket = socket |> clear_flash() |> load()

    case action do
      {:ok, status} -> {:noreply, put_flash(socket, :info, message(status))}
      {:error, reason} -> {:noreply, put_flash(socket, :error, message(reason))}
    end
  end

  @impl true
  def handle_async(:probe, response, socket) do
    socket = assign(socket, testing: nil)

    case response do
      {:ok, :ok} ->
        {:noreply,
         put_flash(
           socket,
           :info,
           dgettext("system", "Connection and vector dimensions verified.")
         )}

      {:ok, {:error, reason}} ->
        {:noreply, put_flash(socket, :error, message(reason))}

      {:exit, _} ->
        {:noreply, put_flash(socket, :error, message(:embedding_unavailable))}
    end
  end

  defp message(:scheduled), do: dgettext("system", "Indexing scheduled.")

  defp message(:paused),
    do: dgettext("system", "Embeddings paused. New searches skip vector lookup.")

  defp message(:removed), do: dgettext("system", "Profile removed.")
  defp message(:duplicate), do: dgettext("system", "This model and width are already saved.")
  defp message(:limit), do: dgettext("system", "Remove a profile before adding another.")

  defp message(:invalid_profile),
    do:
      dgettext("system", "Choose a configured provider, a model name and a width from 1 to 8192.")

  defp message(:invalid_embeddings),
    do:
      dgettext(
        "system",
        "The provider returned an invalid vector. Check the model and dimensions."
      )

  defp message(:active_profile),
    do: dgettext("system", "Pause or switch models before removing this profile.")

  defp message(:passages_disabled),
    do: dgettext("system", "The server has not enabled passage embeddings.")

  defp message(:queue), do: dgettext("system", "Could not schedule indexing. Try again.")

  defp message({:embedding_status, code}),
    do: dgettext("system", "Provider returned HTTP %{status}.", status: code)

  defp message(:embedding_unavailable),
    do: dgettext("system", "Connection failed. Check the provider and try again.")

  defp message(_),
    do: dgettext("system", "Profile unavailable. Check the provider configuration.")

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:system} active="system-embeddings">
      <h1 class="text-2xl font-bold">{@page_title}</h1>
      <.settings_container id="embedding-settings">
        <.settings_header
          id="embedding-overview"
          eyebrow={dgettext("system", "Search")}
          title={dgettext("system", "Embedding models")}
          icon="database-search-outline"
        >
          <:description>
            {dgettext(
              "system",
              "Activation sends queries, metadata and full document text in chunks to the selected provider. Connection tests send only a fixed sample."
            )}
          </:description>
          <:actions>
            <.dm_btn id="embedding-refresh" variant="ghost" phx-click="refresh">
              {dgettext("system", "Refresh")}
            </.dm_btn>
            <.dm_btn
              :if={@status.selected}
              id="embedding-pause"
              variant="secondary"
              phx-click="activate"
              phx-value-id="off"
            >
              {dgettext("system", "Pause")}
            </.dm_btn>
            <.dm_btn
              :if={@status.providers != []}
              id="configure-embedding"
              variant="outline"
              command="show-modal"
              commandfor="embedding-modal"
            >
              {dgettext("system", "Add model")}
            </.dm_btn>
          </:actions>
        </.settings_header>

        <p
          :if={!@status.passages}
          id="embedding-passages-disabled"
          class="text-sm text-on-surface-variant"
        >
          {dgettext(
            "system",
            "Passage embeddings are off. Set EMBEDDING_PASSAGES=true on the server to allow full document text and queries to reach the selected provider. Connection tests remain available."
          )}
        </p>
        <dl class="grid grid-cols-[10rem_1fr] gap-1 text-sm">
          <dt class="text-on-surface-variant">{dgettext("system", "Active model")}</dt>
          <dd id="embedding-active" class="min-w-0 break-all">
            {if @status.active,
              do: @status.active.model,
              else: dgettext("system", "No active embedding model")}
          </dd>
          <%= if counts = @status.counts do %>
            <dt class="text-on-surface-variant">{dgettext("system", "Indexed chunks")}</dt>
            <dd id="embedding-progress">{counts.indexed} / {counts.total}</dd>
            <dt class="text-on-surface-variant">{dgettext("system", "Pending chunks")}</dt>
            <dd>{counts.pending}</dd>
            <dt class="text-on-surface-variant">{dgettext("system", "Waiting to retry")}</dt>
            <dd>{counts.retrying}</dd>
            <dt class="text-on-surface-variant">{dgettext("system", "Items awaiting chunking")}</dt>
            <dd id="embedding-unchunked">{counts.unchunked}</dd>
          <% end %>
        </dl>
        <p
          :if={@status.providers == []}
          id="embedding-disabled"
          class="text-sm text-on-surface-variant"
        >
          {dgettext("system", "Set EMBEDDING_PROVIDERS on the server to allow trusted endpoints.")}
        </p>
        <p
          :if={@status.providers != [] and @status.profiles == []}
          class="text-sm text-on-surface-variant"
        >
          {dgettext("system", "Add a model to test the connection and enable hybrid search.")}
        </p>
        <div :if={@testing} role="status" id="embedding-testing">
          <.dm_loading_spinner size="sm" text={dgettext("system", "Testing connection…")} />
        </div>
        <.dm_table :if={@status.profiles != []} id="embedding-models" data={@status.profiles} hover>
          <:col :let={model} label={dgettext("system", "Model")}>
            <span class="break-all">{model.model}</span>
            <p :if={!model.managed} class="text-sm text-on-surface-variant">
              {dgettext("system", "From environment")}
            </p>
          </:col>
          <:col :let={model} label={dgettext("system", "Provider")}>{model.provider}</:col>
          <:col :let={model} label={dgettext("system", "Dimensions")}>{model.dimensions}</:col>
          <:col :let={model} label={dgettext("system", "Status")}>
            <.dm_badge :if={model.active} variant="success">{dgettext("system", "Active")}</.dm_badge>
            <.dm_badge :if={!model.available} variant="warning">
              {dgettext("system", "Unavailable")}
            </.dm_badge>
            <span :if={model.selected and !model.active}>
              {dgettext("system", "Selected, disabled by server")}
            </span>
            <span :if={model.available and !model.selected}>{dgettext("system", "Inactive")}</span>
          </:col>
          <:col :let={model} label={dgettext("system", "Actions")} label_class="text-right">
            <.row_actions>
              <.row_action
                :if={model.available}
                id={"probe-#{model.id}"}
                label={dgettext("system", "Test connection")}
                icon="connection"
                phx-click="test"
                phx-value-id={model.id}
                aria-disabled={@testing != nil}
              />
              <.row_action
                :if={@status.passages and model.available and !model.active}
                id={"activate-#{model.id}"}
                label={dgettext("system", "Activate model")}
                icon="play-circle-outline"
                phx-click="activate"
                phx-value-id={model.id}
                data-confirm={
                  dgettext(
                    "system",
                    "Send queries, metadata and full document text to %{provider} using %{model}?",
                    provider: model.provider,
                    model: model.model
                  )
                }
              />
              <.row_action
                :if={model.active}
                id="embedding-rebuild"
                label={dgettext("system", "Rebuild active index")}
                icon="refresh"
                destructive
                phx-click="rebuild"
                phx-value-id={model.id}
                data-confirm={
                  dgettext(
                    "system",
                    "Remove and regenerate all vectors for this model? Text search remains available."
                  )
                }
              />
              <.row_action
                :if={model.managed and !model.selected}
                id={"remove-#{model.id}"}
                label={dgettext("system", "Remove profile")}
                icon="delete-outline"
                destructive
                phx-click="remove"
                phx-value-id={model.id}
                data-confirm={dgettext("system", "Remove this profile? Cached vectors will be kept.")}
              />
            </.row_actions>
          </:col>
        </.dm_table>

        <.dm_modal :if={@status.providers != []} id="embedding-modal" close_label={gettext("Close")}>
          <:title>{dgettext("system", "Add embedding model")}</:title>
          <:body>
            <.form for={@form} id="embedding-form" phx-submit="save" class="space-y-4">
              <.dm_select
                id="embedding-provider"
                name="profile[provider]"
                options={Enum.map(@status.providers, &{&1, &1})}
                value={@form[:provider].value}
                label={dgettext("system", "Provider")}
              />
              <.dm_input
                id="embedding-model"
                name="profile[model]"
                value=""
                type="text"
                maxlength={256}
                label={dgettext("system", "Model name")}
                required
              />
              <.dm_input
                id="embedding-width"
                name="profile[dimensions]"
                value=""
                type="number"
                min="1"
                max="8192"
                label={dgettext("system", "Output dimensions")}
                required
              />
              <p :if={@error} class="text-sm text-error" role="alert">{@error}</p>
              <div class="flex justify-end gap-2">
                <.dm_btn type="button" variant="ghost" command="close" commandfor="embedding-modal">
                  {gettext("Cancel")}
                </.dm_btn>
                <.dm_btn type="submit" native_submit variant="primary">
                  {dgettext("system", "Save profile")}
                </.dm_btn>
              </div>
            </.form>
          </:body>
        </.dm_modal>
      </.settings_container>
    </Layouts.app>
    """
  end
end
