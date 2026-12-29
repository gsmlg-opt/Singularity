defmodule SingularityWeb.HistoryLiveTest do
  use SingularityWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Singularity.Fixtures
  alias Singularity.Knowledge

  test "link, navigate back, preview and restore from the item page", %{conn: conn} do
    a = project_fixture(instruction: "Old <script> version")
    b = rfc_fixture(9110)
    {:ok, _} = Knowledge.update_instruction(a, %{"instruction" => "New text"})
    {:ok, view, _} = live(conn, "/knowledge/projects/#{a.id}")
    path = "/knowledge/items/#{a.id}/history"

    {:ok, history, _} =
      view |> element("#item-history") |> render_click() |> follow_redirect(conn, path)

    history |> form("#find-related", q: "RFC 9110") |> render_submit()
    history |> element("#link-#{b.id}") |> render_click()
    assert has_element?(history, "#item-links a[href='/knowledge/ietf-rfcs/9110']")
    {:ok, back, _} = live(conn, "/knowledge/items/#{b.id}/history")
    assert has_element?(back, "#item-links", "Linked from")
    back |> element("#item-links [phx-click='unlink']") |> render_click()
    refute has_element?(back, "#item-links")
    history |> element("#preview-1") |> render_click()
    assert has_element?(history, "#version-preview", "Old <script> version")
    refute has_element?(history, "#version-preview script")
    history |> element("#restore-version") |> render_click()
    assert has_element?(history, "#current-version", "Current version 3")
    assert {:ok, %{text: "Old <script> version"}} = Knowledge.agent_read(%{"id" => a.id})
  end

  test "restoring from an outdated tab does not overwrite a concurrent change", %{conn: conn} do
    a = project_fixture(instruction: "first")
    {:ok, b} = Knowledge.update_instruction(a, %{"instruction" => "second"})
    {:ok, history, _} = live(conn, "/knowledge/items/#{a.id}/history")
    history |> element("#preview-1") |> render_click()
    {:ok, _} = Knowledge.update_instruction(b, %{"instruction" => "third"})
    history |> element("#restore-version") |> render_click()
    assert render(history) =~ "This item changed"
    assert {:ok, %{text: "third"}} = Knowledge.agent_read(%{"id" => a.id})
  end
end
