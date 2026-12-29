defmodule SingularityWeb.SystemLive.Agents do
  use SingularityWeb, :live_view
  import SingularityWeb.ItemComponents, only: [format_time: 1]
  alias Singularity.Settings

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(page_title: dgettext("system", "Agent access"))
      |> load()

    {:ok, socket, temporary_assigns: [secret: nil]}
  end

  defp load(socket) do
    assign(socket,
      overview: Settings.agent_overview(),
      env_enabled?: SingularityWeb.AgentAccess.environment_enabled?(),
      reveal: nil,
      form_error: nil
    )
  end

  @impl true
  def handle_event(action, _, socket) when action in ["refresh", "dismiss"] do
    {:noreply, load(socket)}
  end

  def handle_event("issue", params, socket) do
    case Settings.issue_agent_token(params["name"]) do
      {:error, :invalid_name} ->
        {:noreply,
         assign(socket,
           form_error: dgettext("system", "Enter a client name with 1 to 64 characters.")
         )}

      {:error, :duplicate_name} ->
        {:noreply, assign(socket, form_error: dgettext("system", "This client name is in use."))}

      result ->
        finish(result, socket)
    end
  end

  def handle_event(action, params, socket) when action in ["rotate", "revoke"] do
    id = number(params["id"])
    generation = number(params["generation"])

    result =
      case action do
        "rotate" -> Settings.rotate_agent_token(id, generation)
        "revoke" -> Settings.revoke_agent_token(id, generation)
      end

    finish(result, socket)
  end

  defp number(value) when is_binary(value) and byte_size(value) <= 19 do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp number(_), do: nil

  defp finish({:ok, :revoked}, socket) do
    {:noreply, socket |> load() |> put_flash(:info, dgettext("system", "Token revoked."))}
  end

  defp finish({:ok, secret}, socket) when is_binary(secret) do
    # The plaintext goes out in one LiveView diff. Only a timer reference survives the render.
    ref = make_ref()
    Process.send_after(self(), {:hide, ref}, :timer.minutes(1))
    {:noreply, socket |> load() |> assign(reveal: ref, secret: secret)}
  end

  defp finish({:error, _reason}, socket) do
    {:noreply,
     socket
     |> load()
     |> put_flash(
       :error,
       dgettext("system", "Agent access changed. Review the current settings and try again.")
     )}
  end

  @impl true
  def handle_info({:hide, ref}, socket) do
    {:noreply, if(socket.assigns.reveal == ref, do: assign(socket, reveal: nil), else: socket)}
  end

  defp operation("mcp"), do: "MCP"
  defp operation("search"), do: dgettext("system", "API search")
  defp operation("read"), do: dgettext("system", "API read")
  defp operation("management"), do: dgettext("system", "Token management")

  defp decision("environment"), do: dgettext("system", "Allowed by environment token")
  defp decision("managed"), do: dgettext("system", "Allowed by managed token")
  defp decision("origin"), do: dgettext("system", "Rejected origin")
  defp decision("unauthorized"), do: dgettext("system", "Invalid or missing token")
  defp decision("issued"), do: dgettext("system", "Issued")
  defp decision("rotated"), do: dgettext("system", "Rotated")
  defp decision("revoked"), do: dgettext("system", "Revoked")

  defp token_identity(nil, _), do: "—"

  defp token_identity(id, generation),
    do: dgettext("system", "#%{id} · generation %{generation}", id: id, generation: generation)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:system} active="system-agents">
      <h1 class="text-2xl font-bold">{@page_title}</h1>
      <.settings_container id="agent-settings">
        <.settings_header
          id="agent-status"
          icon="account-key-outline"
          eyebrow={dgettext("system", "Authentication")}
          title={dgettext("system", "MCP and JSON API")}
        >
          <:description>
            {dgettext(
              "system",
              "Each token can read all knowledge and its history. Restrict this page to trusted operators."
            )}
          </:description>
          <:actions>
            <.dm_btn id="refresh-agents" variant="ghost" phx-click="refresh">
              {dgettext("system", "Refresh")}
            </.dm_btn>
            <.dm_btn
              :if={@overview.enabled? && !@reveal}
              id="new-agent"
              variant="outline"
              command="show-modal"
              commandfor="agent-modal"
            >
              {dgettext("system", "Issue token")}
            </.dm_btn>
          </:actions>
        </.settings_header>

        <dl class="grid grid-cols-[10rem_1fr] gap-1 text-sm">
          <dt class="text-on-surface-variant">{dgettext("system", "Environment token")}</dt>
          <dd id="agent-env">
            {if @env_enabled?,
              do: dgettext("system", "Configured in SINGULARITY_AGENT_TOKEN"),
              else: dgettext("system", "Not set")}
          </dd>
          <dt class="text-on-surface-variant">{dgettext("system", "Managed tokens")}</dt>
          <dd id="agent-management" class="break-words">
            {if @overview.enabled?,
              do: dgettext("system", "Enabled"),
              else:
                dgettext(
                  "system",
                  "Disabled. Set SINGULARITY_AGENT_MANAGEMENT=true to enable managed tokens."
                )}
          </dd>
        </dl>

        <section
          :if={@reveal}
          id="issued-credential"
          role="status"
          class="space-y-3 rounded-lg border border-outline-variant p-4"
        >
          <h2 class="text-lg font-semibold">
            {dgettext("system", "Copy this token to your secret store now")}
          </h2>
          <p class="text-sm text-on-surface-variant">
            {dgettext(
              "system",
              "This is the only time you can view it. It disappears after one minute."
            )}
          </p>
          <code id="agent-secret" class="block select-all break-all">{@secret}</code>
          <.dm_btn id="dismiss-secret" variant="outline" phx-click="dismiss">
            {dgettext("system", "Dismiss")}
          </.dm_btn>
        </section>

        <section class="space-y-3">
          <h2 class="text-lg font-semibold">{dgettext("system", "Clients")}</h2>
          <p :if={@overview.tokens == []} class="text-sm text-on-surface-variant">
            {dgettext("system", "No managed tokens.")}
          </p>
          <.dm_table :if={@overview.tokens != []} id="agent-tokens" data={@overview.tokens} hover>
            <:col :let={token} label={dgettext("system", "Client")}>
              <p class="break-all">{token.name}</p>
              <p class="text-sm text-on-surface-variant">
                {token_identity(token.id, token.generation)}
              </p>
            </:col>
            <:col :let={token} label={dgettext("system", "Last issued")}>
              {format_time(token.updated_at)}
            </:col>
            <:col :let={token} label={dgettext("system", "Actions")} label_class="text-right">
              <.row_actions :if={@overview.enabled?}>
                <.row_action
                  id={"rotate-agent-#{token.id}"}
                  label={dgettext("system", "Rotate token")}
                  icon="refresh"
                  phx-click="rotate"
                  phx-value-id={token.id}
                  phx-value-generation={token.generation}
                  destructive
                  data-confirm={
                    dgettext(
                      "system",
                      "Replace the token for %{name}? The previous token stops working immediately.",
                      name: token.name
                    )
                  }
                />
                <.row_action
                  id={"revoke-agent-#{token.id}"}
                  label={dgettext("system", "Revoke token")}
                  icon="delete-outline"
                  phx-click="revoke"
                  phx-value-id={token.id}
                  phx-value-generation={token.generation}
                  destructive
                  data-confirm={dgettext("system", "Revoke the token for %{name}?", name: token.name)}
                />
              </.row_actions>
            </:col>
          </.dm_table>
        </section>

        <section class="space-y-3">
          <h2 class="text-lg font-semibold">{dgettext("system", "Recent access")}</h2>
          <p class="text-sm text-on-surface-variant">
            {dgettext(
              "system",
              "Up to 50 recent authorization decisions and token changes. Access decisions precede query execution."
            )}
          </p>
          <p :if={@overview.events == []} class="text-sm text-on-surface-variant">
            {dgettext("system", "No access events.")}
          </p>
          <.dm_table :if={@overview.events != []} id="agent-events" data={@overview.events} hover>
            <:col :let={event} label={dgettext("system", "Operation")}>
              {operation(event.operation)}
            </:col>
            <:col :let={event} label={dgettext("system", "Time")}>
              {format_time(event.inserted_at)}
            </:col>
            <:col :let={event} label={dgettext("system", "Token")}>
              {token_identity(event.token_id, event.generation)}
            </:col>
            <:col :let={event} label={dgettext("system", "Decision")}>
              <.dm_badge variant={
                if event.decision in ["origin", "unauthorized", "revoked"],
                  do: "warning",
                  else: "success"
              }>
                {decision(event.decision)}
              </.dm_badge>
            </:col>
          </.dm_table>
        </section>

        <.dm_modal
          :if={@overview.enabled? && !@reveal}
          id="agent-modal"
          close_label={gettext("Close")}
        >
          <:title>{dgettext("system", "Issue a read-only token")}</:title>
          <:body>
            <form id="agent-form" phx-submit="issue" class="space-y-4">
              <.dm_input
                id="agent-client"
                name="name"
                value=""
                label={dgettext("system", "Client name")}
                required
                maxlength="64"
                autocomplete="off"
              />
              <p :if={@form_error} role="alert" class="text-sm text-error">{@form_error}</p>
              <div class="flex justify-end gap-2">
                <.dm_btn type="button" variant="ghost" command="close" commandfor="agent-modal">
                  {gettext("Cancel")}
                </.dm_btn>
                <.dm_btn native_submit variant="primary">{dgettext("system", "Issue token")}</.dm_btn>
              </div>
            </form>
          </:body>
        </.dm_modal>
      </.settings_container>
    </Layouts.app>
    """
  end
end
