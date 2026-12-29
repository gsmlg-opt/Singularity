defmodule SingularityWeb.ExcerptLiveTest do
  use SingularityWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Singularity.Fixtures
  alias Singularity.Knowledge
  alias SingularityWeb.KnowledgeLive.{Excerpt, Search}

  test "the preview links to a pinned location, centers a late hit and escapes source text" do
    text =
      String.duplicate("a", 500) <>
        "needle <script>alert(1)</script>" <> String.duplicate("b", 500)

    item = rfc_fixture(9110, content: text)
    {:ok, read} = Knowledge.agent_read(%{"id" => item.id})

    passage = %{
      chapter: "Introduction",
      page: 4,
      paragraph: 2,
      text: text,
      citation: %{read.citation | section: "content"}
    }

    html = render_component(&Search.passage_preview/1, passage: passage, query: "needle")

    assert html =~ "Introduction · Page 4 · Paragraph 2"
    assert html =~ "/knowledge/items/#{item.id}/excerpt?"
    assert html =~ read.citation.sha256
    assert html =~ "needle &lt;script&gt;"
    refute html =~ String.duplicate("a", 100)
    refute html =~ String.duplicate("b", 300)
  end

  test "the reader moves by grapheme without splitting Unicode, even on a partial final page", %{
    conn: conn
  } do
    item = rfc_fixture(9110, content: "A👩🏽‍💻文界Z")
    {:ok, read} = Knowledge.agent_read(%{"id" => item.id, "limit" => 2})
    {:ok, view, _} = live(conn, Excerpt.path(read.citation))

    assert has_element?(view, "#excerpt-text", "A👩🏽‍💻")
    assert has_element?(view, "#excerpt-location", "Characters 1–2")
    assert has_element?(view, "#excerpt-citation", read.citation.sha256)
    assert has_element?(view, "#excerpt-source[href='/knowledge/ietf-rfcs/9110']")
    refute has_element?(view, "#excerpt-previous")

    view |> element("#excerpt-next") |> render_click()
    assert has_element?(view, "#excerpt-text", "文界")
    view |> element("#excerpt-next") |> render_click()
    assert has_element?(view, "#excerpt-text", "Z")
    refute has_element?(view, "#excerpt-next")
    view |> element("#excerpt-previous") |> render_click()
    assert has_element?(view, "#excerpt-text", "文界")
  end

  test "an old link remains pinned to its version and renders markup as text", %{conn: conn} do
    item = project_fixture(instruction: "<script>archived()</script>")
    {:ok, read} = Knowledge.agent_read(%{"id" => item.id})
    {:ok, _} = Knowledge.update_instruction(item, %{"instruction" => "Current version"})

    {:ok, view, _} = live(conn, Excerpt.path(read.citation))
    assert has_element?(view, "#excerpt-source[href='/knowledge/projects/#{item.id}']")
    assert has_element?(view, "#excerpt-text", "archived()")
    refute has_element?(view, "#excerpt-text script")
    refute has_element?(view, "#excerpt-text", "Current version")
  end

  test "a changed hash, missing fields or malformed requests never display unpinned text", %{
    conn: conn
  } do
    item = project_fixture(instruction: "sensitive section")
    {:ok, %{citation: citation}} = Knowledge.agent_read(%{"id" => item.id})
    {:ok, view, _} = live(conn, Excerpt.path(citation))

    for path <- [
          Excerpt.path(%{citation | sha256: String.duplicate("0", 64)}),
          Excerpt.path(Map.delete(citation, :revision)),
          Excerpt.path(Map.delete(citation, :sha256)),
          Excerpt.path(%{citation | section: "auto"}),
          Excerpt.path(%{citation | limit: 8001}),
          Excerpt.path(%{citation | offset: 999}),
          Excerpt.path(%{citation | revision: 999}),
          Excerpt.path(citation) <> "&extra=1"
        ] do
      render_patch(view, path)
      assert has_element?(view, "#excerpt-error")
      refute has_element?(view, "#excerpt-text")
      refute render(view) =~ "sensitive section"
    end
  end
end
