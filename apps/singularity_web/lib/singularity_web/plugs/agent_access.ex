defmodule SingularityWeb.AgentAccess do
  @moduledoc "A separate machine-only interface. Web sessions never authorize agent access."
  import Plug.Conn
  alias Singularity.Settings

  def init(opts), do: opts

  def environment_enabled? do
    token = Application.get_env(:singularity_web, :agent_token)
    is_binary(token) and byte_size(token) >= 32
  end

  def call(conn, _) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    if environment_enabled?() or Settings.agent_management?() do
      case Settings.authorize_agent(operation(conn), claim(conn)) do
        :origin -> deny(conn, 403)
        :unauthorized -> conn |> put_resp_header("www-authenticate", "Bearer") |> deny(401)
        decision when decision in [:managed, :environment] -> conn
      end
    else
      deny(conn, 404)
    end
  end

  defp operation(%{path_info: ["mcp"]}), do: :mcp
  defp operation(%{path_info: ["api", "v1", "knowledge"]}), do: :search
  defp operation(_), do: :read

  defp claim(conn) do
    case {get_req_header(conn, "origin"), get_req_header(conn, "authorization")} do
      {[_ | _], _} ->
        :origin

      {[], ["Bearer " <> presented]} ->
        token = Application.get_env(:singularity_web, :agent_token)

        if is_binary(token) and byte_size(token) >= 32 and
             Plug.Crypto.secure_compare(presented, token),
           do: :environment,
           else: presented

      _ ->
        nil
    end
  end

  defp deny(conn, status), do: conn |> send_resp(status, "") |> halt()
end
