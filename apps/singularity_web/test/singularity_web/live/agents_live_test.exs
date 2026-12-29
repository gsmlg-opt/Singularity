defmodule SingularityWeb.AgentsLiveTest do
  use SingularityWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias Singularity.Settings

  setup do
    for {app, key} <- [singularity: :agent_management, singularity_web: :agent_token] do
      previous = Application.fetch_env(app, key)
      Application.delete_env(app, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(app, key, value)
          :error -> Application.delete_env(app, key)
        end
      end)
    end

    :ok
  end

  defp token(html) do
    [secret] = Regex.run(~r/sgt_[a-zA-Z0-9_-]{43}/, html)
    secret
  end

  defp client(conn, secret), do: put_req_header(conn, "authorization", "Bearer " <> secret)

  test "the web interface cannot enable credentials on an unconfigured service", %{conn: conn} do
    {:ok, view, _} = live(conn, "/system/agents")
    assert has_element?(view, "#agent-management", "Disabled")
    refute has_element?(view, "#new-agent")
    refute has_element?(view, "#agent-modal")
    render_submit(view, "issue", %{"name" => "forged"})
    assert Settings.agent_overview().tokens == []
    assert response(get(conn, "/mcp"), 404) == ""
    assert Settings.agent_overview().events == []
  end

  test "one-time disclosure, rotation and revocation cover both APIs", %{conn: conn} do
    Application.put_env(:singularity, :agent_management, true)
    {:ok, view, _} = live(conn, "/system/agents")
    view |> form("#agent-form", name: "   ") |> render_submit()
    assert has_element?(view, "#agent-form [role='alert']")
    first = view |> form("#agent-form", name: "Reader") |> render_submit() |> token()
    [%{id: id}] = Settings.agent_overview().tokens
    assert has_element?(view, "#agent-secret", first)
    refute has_element?(view, "#agent-modal")
    view |> element("#dismiss-secret") |> render_click()
    refute render(view) =~ first
    assert has_element?(view, "#agent-tokens", "Reader")

    assert %{"results" => []} =
             json_response(get(client(conn, first), "/api/v1/knowledge?q=absent"), 200)

    second = view |> element("#rotate-agent-#{id}") |> render_click() |> token()
    refute first == second
    assert response(get(client(conn, first), "/mcp"), 401) == ""

    ping =
      client(conn, second)
      |> put_req_header("content-type", "application/json")
      |> post("/mcp", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "ping"}))

    assert %{"id" => 1, "result" => %{}} = json_response(ping, 200)
    assert get_resp_header(ping, "cache-control") == ["no-store"]
    {:ok, other, html} = live(conn, "/system/agents")
    refute html =~ first
    refute html =~ second
    assert has_element?(other, "#agent-events", "Allowed by managed token")
    other |> element("#revoke-agent-#{id}") |> render_click()
    refute has_element?(other, "#agent-tokens")
    assert response(get(client(conn, second), "/api/v1/knowledge?q=test"), 401) == ""
  end

  test "deployment credential survives disabling management and history excludes request data", %{
    conn: conn
  } do
    env = Base.url_encode64(:crypto.strong_rand_bytes(32))
    Application.put_env(:singularity_web, :agent_token, env)
    assert json_response(get(client(conn, env), "/api/v1/knowledge?q=private-query"), 200)

    denied =
      client(conn, env) |> put_req_header("origin", "https://private.example.net") |> get("/mcp")

    assert response(denied, 403) == ""
    dup = client(conn, env)
    duplicate = %{dup | req_headers: [{"authorization", "Bearer " <> env} | dup.req_headers]}
    assert response(get(duplicate, "/api/v1/knowledge/11"), 401) == ""
    {:ok, view, html} = live(conn, "/system/agents")
    assert has_element?(view, "#agent-env", "SINGULARITY_AGENT_TOKEN")
    assert has_element?(view, "#agent-events", "Allowed by environment token")
    assert has_element?(view, "#agent-events", "Rejected origin")
    assert has_element?(view, "#agent-events", "Invalid or missing token")
    refute has_element?(view, "#new-agent")

    for private <- [env, "private-query", "private.example.net"] do
      refute html =~ private
    end
  end
end
