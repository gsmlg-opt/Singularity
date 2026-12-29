defmodule SingularityWeb.AgentAccess do
  @moduledoc "A separate machine-only interface. Web sessions never authorize agent access."
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _) do
    conn = put_resp_header(conn, "cache-control", "no-store")
    token = Application.get_env(:singularity_web, :agent_token)

    cond do
      not is_binary(token) or byte_size(token) < 32 ->
        deny(conn, 404)

      get_req_header(conn, "origin") != [] ->
        deny(conn, 403)

      not authenticated?(conn, token) ->
        conn |> put_resp_header("www-authenticate", "Bearer") |> deny(401)

      true ->
        conn
    end
  end

  defp authenticated?(conn, token) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> presented] -> Plug.Crypto.secure_compare(presented, token)
      _ -> false
    end
  end

  defp deny(conn, status), do: conn |> send_resp(status, "") |> halt()
end
