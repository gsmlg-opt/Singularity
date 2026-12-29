defmodule SingularityWeb.AgentControllerTest do
  use SingularityWeb.ConnCase, async: false
  import Singularity.Fixtures

  setup %{conn: conn} do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32))
    key = :agent_token
    old = Application.fetch_env(:singularity_web, key)
    Application.put_env(:singularity_web, key, token)

    on_exit(fn ->
      case old do
        {:ok, previous} -> Application.put_env(:singularity_web, key, previous)
        :error -> Application.delete_env(:singularity_web, key)
      end
    end)

    {:ok, auth: put_req_header(conn, "authorization", "Bearer " <> token)}
  end

  defp post_rpc(conn, msg) do
    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> post("/mcp", Jason.encode!(Map.put(msg, :jsonrpc, "2.0")))
  end

  defp rpc(conn, method, params) do
    post_rpc(conn, %{id: 12, method: method, params: params}) |> json_response(200)
  end

  test "both endpoints require independent machine credentials", %{conn: conn, auth: auth} do
    assert response(get(conn, "/api/v1/knowledge?q=hi"), 401) == ""
    assert response(post_rpc(conn, %{method: "ping", id: 1}), 401) == ""

    assert response(put_req_header(auth, "origin", "https://example.org") |> get("/mcp"), 403) ==
             ""

    assert response(get(auth, "/mcp"), 405) == ""
    Application.delete_env(:singularity_web, :agent_token)
    assert response(get(auth, "/api/v1/knowledge?q=hi"), 404) == ""
  end

  test "MCP initialization, notification, discovery and tool call", %{auth: auth} do
    item = rfc_fixture(9110, content: "protocol specification")

    init =
      rpc(auth, "initialize", %{
        protocolVersion: "2025-11-25",
        capabilities: %{},
        clientInfo: %{name: "fixture", version: "1"}
      })

    assert init["result"]["protocolVersion"] == "2025-11-25"
    assert response(post_rpc(auth, %{method: "notifications/initialized"}), 202) == ""
    assert %{"result" => %{"tools" => [_, _]}} = rpc(auth, "tools/list", %{})
    result = rpc(auth, "tools/call", %{name: "knowledge_search", arguments: %{q: "protocol"}})

    assert get_in(result, ["result", "structuredContent", "results"]) |> hd() |> Map.fetch!("id") ==
             item.id

    read = rpc(auth, "tools/call", %{name: "knowledge_read", arguments: %{id: item.id}})
    assert read["result"]["structuredContent"]["text"] == "protocol specification"
    assert rpc(auth, "tools/call", %{name: "write", arguments: %{}})["error"]["code"] == -32602

    assert rpc(auth, "tools/call", %{name: "knowledge_read", arguments: %{id: -1}})["result"][
             "isError"
           ]

    assert rpc(auth, "delete", %{})["error"]["code"] == -32601

    assert response(
             post_rpc(put_req_header(auth, "mcp-protocol-version", "unknown"), %{
               id: 1,
               method: "ping"
             }),
             400
           ) == ""

    assert json_response(post_rpc(auth, %{id: 1}), 400)["error"]["code"] == -32600
  end

  test "citations are bounded, replayable and detect intervening changes", %{auth: auth} do
    item =
      project_fixture(
        title: "acme/engine",
        instruction: "你好世界",
        attributes: %{"private" => "do not return"}
      )

    url = "/api/v1/knowledge/#{item.id}"

    assert [%{"id" => id}] =
             json_response(get(auth, "/api/v1/knowledge?q=engine"), 200)["results"]

    assert id == item.id
    data = json_response(get(auth, url <> "?offset=1&limit=2"), 200)
    assert data["text"] == "好世"
    assert data["next_offset"] == 3
    refute inspect(data) =~ "do not return"
    assert {:ok, %{text: "好世"}} = Singularity.Knowledge.agent_read(data["citation"])
    {:ok, _} = Singularity.Knowledge.update_instruction(item, %{"instruction" => "new"})

    assert %{"error" => "citation_changed"} =
             json_response(
               get(auth, url <> "?section=instruction&sha256=" <> data["citation"]["sha256"]),
               409
             )

    assert json_response(get(auth, url <> "?limit=8001"), 400)
    assert json_response(get(auth, "/api/v1/knowledge/bad"), 400)
    assert json_response(get(auth, "/api/v1/knowledge/99999999"), 404)
  end
end
