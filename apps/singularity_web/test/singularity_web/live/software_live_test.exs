defmodule SingularityWeb.SoftwareLiveTest do
  use SingularityWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Singularity.Fixtures
  alias Singularity.{Knowledge, Sources}

  defp package(registry, name, extra \\ %{}) do
    project_fixture(
      kind: "software_package",
      external_id: "#{registry}:#{name}",
      title: name,
      url: "https://example.org/#{name}",
      attributes:
        Map.merge(%{"registry" => registry, "package" => name, "version" => "1.0.0"}, extra)
    )
  end

  test "software sources include package and repository configurations", %{conn: conn} do
    {:ok, picker, _} = live(conn, ~p"/source/sources/new")

    for kind <-
          ~w(github_repository github_organization gitlab_project gitlab_group hex_package npm_package pypi_package crates_package go_module pub_package) do
      assert has_element?(picker, "#type-#{kind}")
    end

    {:ok, hex, _} = live(conn, ~p"/source/sources/new?kind=hex_package")

    hex
    |> form("#source-form", source: %{name: "Plug", config: %{package: "plug"}})
    |> render_submit()

    assert [pkg] = Sources.list_sources()
    assert pkg.config["package"] == "plug"
    assert_redirect(hex, ~p"/source/sources/#{pkg.id}")

    {:ok, github, _} = live(conn, ~p"/source/sources/new?kind=github_repository")
    assert has_element?(github, "#github-access-note", "private data")
    assert has_element?(github, "#config-scope option[value=discussions]")

    github
    |> form("#source-form",
      source: %{name: "Acme", config: %{repo: "org/project", scope: "issues", access: "public"}}
    )
    |> render_submit()

    assert [_, repo] = Sources.list_sources()
    assert repo.config == %{"repo" => "org/project", "scope" => "issues", "access" => "public"}
    assert_redirect(github, ~p"/source/sources/#{repo.id}")
  end

  test "filtering by registry, type and literal text resets pagination", %{conn: conn} do
    item =
      package("hex", "query_engine", %{
        "dependencies" => %{"dep" => "~> 1.0"},
        "versions" => ["1.0.0"]
      })

    other = package("npm", "query_engine")
    package("hex", "queryxengine")
    for n <- 1..28, do: package("hex", "lib#{n}")

    {:ok, view, _} = live(conn, ~p"/knowledge/software")
    assert has_element?(view, "#page-next")
    view |> element("#page-next") |> render_click()
    assert_patch(view, ~p"/knowledge/software?page=2")
    assert has_element?(view, "#page-prev")

    filters = %{provider: "hex", kind: "software_package", q: "query_engine"}
    view |> form("#software-filters", filters: filters) |> render_change()
    assert_patch(view, ~p"/knowledge/software?#{filters}")

    assert has_element?(
             view,
             "#record-#{item.id} a[href='/knowledge/software/#{item.id}']",
             "query_engine"
           )

    refute has_element?(view, "#record-#{other.id}")
    refute has_element?(view, "#page-prev")
    assert has_element?(view, "#record-count", "1 record on this page")

    assert {[row], false} = Knowledge.software_items(filters, filters.kind, 1)
    refute Map.has_key?(row.attributes, "dependencies")
    refute Map.has_key?(row.attributes, "versions")
    assert {[], false} = Knowledge.software_items("%", "", 1)
  end

  test "dependency links use the same registry and upstream links go through confirmation", %{
    conn: conn
  } do
    dependency = package("hex", "plug")
    wrong = package("npm", "plug")

    pkg =
      package("hex", "example", %{
        "versions" => ["1.0.0", "0.9.0"],
        "versions_total" => 20,
        "versions_truncated" => true,
        "dependencies" => %{"plug" => "~> 1.14", "other" => "~> 0.8"},
        "dependencies_total" => 12,
        "dependencies_truncated" => true,
        "homepage" => "https://secret@example.org/hidden",
        "docs" => "https://hexdocs.pm/example",
        "license" => "MIT"
      })

    {:ok, view, html} = live(conn, ~p"/knowledge/software/#{pkg.id}")
    assert has_element?(view, "#item-history[href='/knowledge/items/#{pkg.id}/history']")
    assert has_element?(view, "#software-header a[href^='/out?']", "Documentation")
    assert has_element?(view, "#record-details", "MIT")
    assert has_element?(view, "#versions", "Showing 2 of 20 versions")
    assert has_element?(view, "#dependencies", "Showing 2 of 12 dependencies")

    assert has_element?(
             view,
             "#package-dependencies a[href='/knowledge/software/#{dependency.id}']",
             "plug"
           )

    refute has_element?(view, "#package-dependencies a[href='/knowledge/software/#{wrong.id}']")
    assert has_element?(view, "#package-dependencies", "~> 1.14")
    refute html =~ "secret"
  end

  test "a repository record links back to its project, with untrusted content shown as text", %{
    conn: conn
  } do
    project = project_fixture(title: "org/repo")

    record =
      project_fixture(
        kind: "software_issue",
        title: "RenderRegression",
        external_id: "github:org/repo:issue:12",
        content: "<img src='https://tracker.example/pixel'><script>alert(1)</script>",
        attributes: %{
          "provider" => "github",
          "path" => "org/repo",
          "repository" => project.external_id,
          "number" => 12
        }
      )

    assert_raise Ecto.NoResultsError, fn -> Knowledge.software_item!(project.id) end
    assert_raise Ecto.NoResultsError, fn -> Knowledge.software_item!("bad") end
    assert {[found], false} = Knowledge.software_items(project.external_id, "", 1)
    assert found.id == record.id

    {:ok, detail, _} = live(conn, ~p"/knowledge/software/#{record.id}")
    assert has_element?(detail, "#record-project[href='/knowledge/projects/#{project.id}']")
    assert has_element?(detail, "#record-body pre", "alert(1)")
    refute has_element?(detail, "#record-body img")
    refute has_element?(detail, "#record-body script")

    {:ok, search, _} = live(conn, ~p"/knowledge?q=RenderRegression")

    assert has_element?(
             search,
             "a[href='/knowledge/software/#{record.id}']",
             "org/repo · RenderRegression"
           )

    run = fetch_run_fixture(source_fixture(), added_count: 1)
    item_change_fixture(run, record, change: "added")
    {:ok, changes, _} = live(conn, ~p"/source/runs/#{run.id}")
    assert has_element?(changes, "#run-changes a[href='/knowledge/software/#{record.id}']")
  end
end
