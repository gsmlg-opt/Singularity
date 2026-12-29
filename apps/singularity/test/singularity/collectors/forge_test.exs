defmodule Singularity.Collectors.ForgeTest do
  use Singularity.DataCase, async: true
  use Styx.Testing, repo: Singularity.Repo
  alias Singularity.{Collection, GitHub, Settings, Sources}

  alias Singularity.Collectors.{
    Forge,
    GithubOrganization,
    GithubRepository,
    GitlabGroup,
    GitlabProject
  }

  alias Singularity.Knowledge.{FetchDetailsWorker, FetchReadmeWorker, Item}

  @now ~U[2026-12-29 12:30:00Z]
  @single %{"repo" => "elixir-lang/elixir"}

  setup do
    HTTP.Test.verify_on_exit!()
  end

  defp fixture(name), do: File.read!(Path.expand("../../fixtures/forge/#{name}.json", __DIR__))

  defp project,
    do: JSON.decode!(File.read!(Path.expand("../../fixtures/github_api/elixir.json", __DIR__)))

  test "four source types dispatch to host queues with safe defaults" do
    for {module, config, queue, scope} <- [
          {GithubRepository, @single, :github_api, "all"},
          {GithubOrganization, %{"organization" => "elixir-lang"}, :github_api, "metadata"},
          {GitlabProject, %{"project" => "group/sub/core"}, :gitlab_api, "all"},
          {GitlabGroup, %{"group" => "group/sub"}, :gitlab_api, "metadata"}
        ] do
      assert {:ok, %{fields: [_, _ | _]}} = Sources.fetch_source_type(module.kind())
      assert module.queue() == queue

      assert {:ok, source} =
               Sources.create_source(%{
                 "kind" => module.kind(),
                 "config" => config,
                 "name" => module.label()
               })

      assert source.config["scope"] == scope
      assert {:ok, job} = Collection.enqueue(source.id)
      assert job.queue == Atom.to_string(queue)
    end

    for path <- [
          "",
          "namespace/a/b",
          "../repo",
          "owner/%2F",
          "owner/..",
          "https://github.com/owner/name",
          "owner/repo?k=secret"
        ] do
      assert {:error, _} = GithubRepository.validate_config(%{"repo" => path})
    end

    for path <- [
          "",
          "sub//repo",
          "namespace/..",
          "namespace/%2f",
          "https://gitlab.com/group/name"
        ] do
      assert {:error, _} = GitlabProject.validate_config(%{"project" => path})
    end

    assert {:error, _} =
             GithubRepository.validate_config(Map.put(@single, "scope", "discussions"))

    assert {:error, _} =
             GitlabGroup.validate_config(%{"group" => "h5bp", "access" => "authenticated"})

    assert {:error, _} =
             GitlabGroup.validate_config(%{"group" => "h5bp", "scope" => "discussions"})
  end

  test "public repository fetch captures metadata, README, changelog, releases and issues without using a saved token" do
    {:ok, _} = Settings.put_github_token("private-token")

    {:ok, source} =
      Sources.create_source(%{
        "kind" => GithubRepository.kind(),
        "config" => @single,
        "name" => "Elixir"
      })

    project = project()
    releases = fixture("github-releases")
    issues = fixture("github-issues")

    HTTP.Test.expect(GitHub, 5, fn req ->
      assert req.url.host == "api.github.com"
      assert HTTP.Headers.get(req.headers, "authorization") == nil
      assert req.transport_options[:redirect] == :manual

      case req.url.path do
        "/repos/elixir-lang/elixir" ->
          HTTP.Test.json(project)

        "/repos/elixir-lang/elixir/readme" ->
          assert HTTP.Headers.get(req.headers, "accept") == "application/vnd.github.raw+json"
          HTTP.Test.text("# Elixir\nRelease documentation")

        "/repos/elixir-lang/elixir/contents/CHANGELOG.md" ->
          HTTP.Test.text("# Release notes")

        "/repos/elixir-lang/elixir/releases" ->
          HTTP.Test.response(200, releases)

        "/repos/elixir-lang/elixir/issues" ->
          assert URI.decode_query(req.url.query)["state"] == "all"
          HTTP.Test.response(200, issues)
      end
    end)

    for count <- 1..4 do
      assert {:more, %{page_count: ^count}} = Collection.run(source, @now)
    end

    assert {:ok, %{item_count: 5, page_count: 5, skipped_count: 0} = run} =
             Collection.run(source, @now)

    assert length(Collection.archive_pages(run.id)) == 5
    assert Repo.aggregate(Item, :count) == 5

    project = Repo.get_by!(Item, kind: "software_project")
    assert project.external_id == "github.com/elixir-lang/elixir"
    assert project.attributes["collector_access"] == "public"
    assert project.attributes["language"] == "Elixir"
    issue = Repo.get_by!(Item, kind: "software_issue")
    assert issue.external_id == "github:elixir-lang/elixir:issue:16346"
    assert issue.attributes["number"] == 16346
    assert issue.content =~ "Existing issue"
    assert issue.url == "https://github.com/elixir-lang/elixir/issues/16346"

    release = Repo.get_by!(Item, kind: "software_release")
    assert release.attributes["tag"] == "v1.21-latest"
    assert release.published_at == ~U[2026-11-27 09:42:46Z]
    assert release.content =~ "Automated release"

    assert Repo.get_by!(Item, external_id: "github:elixir-lang/elixir:file:changelog").content ==
             "# Release notes"

    assert {[%{id: id}], false} =
             Singularity.Knowledge.search_items("documentation", 1, 20, :lexical)

    assert Repo.get!(Item, id).kind == "software_file"
  end

  test "public projects stay anonymous during refresh even after an authenticated subscription" do
    {:ok, _} = Settings.put_github_token("fixture-key")
    repo = project()

    for {access, authorization} <- [{"public", nil}, {"authenticated", "Bearer fixture-key"}] do
      {:ok, source} =
        Sources.create_source(%{
          "kind" => GithubRepository.kind(),
          "config" => Map.merge(@single, %{"scope" => "metadata", "access" => access}),
          "name" => "Elixir #{access}"
        })

      HTTP.Test.expect(GitHub, fn req ->
        assert HTTP.Headers.get(req.headers, "authorization") == authorization
        HTTP.Test.json(repo)
      end)

      assert {:ok, %{item_count: 1}} = Collection.run(source, @now)
      item = Repo.get_by!(Item, external_id: "github.com/elixir-lang/elixir")
      assert item.attributes["collector_access"] == "public"

      HTTP.Test.expect(GitHub, fn req ->
        assert req.url.path == "/repos/elixir-lang/elixir"
        assert HTTP.Headers.get(req.headers, "authorization") == nil
        HTTP.Test.json(Map.put(repo, "stargazers_count", 42))
      end)

      assert :ok = perform_job(FetchDetailsWorker, %{item_id: item.id})

      assert %{
               "collector_access" => "public",
               "provider" => "github",
               "path" => "elixir-lang/elixir",
               "repository" => "github.com/elixir-lang/elixir",
               "stars" => 42
             } = Repo.reload!(item).attributes

      HTTP.Test.expect(GitHub, fn req ->
        assert req.url.path == "/repos/elixir-lang/elixir/readme"
        assert HTTP.Headers.get(req.headers, "authorization") == nil
        HTTP.Test.text("# Public README")
      end)

      assert :ok = perform_job(FetchReadmeWorker, %{item_id: item.id})
      assert Repo.reload!(item).readme == "# Public README"
    end
  end

  test "organization discovery contains untrusted member data and follows the selected stages only" do
    config = %{"organization" => "acme", "scope" => "releases"}

    HTTP.Test.expect(GitHub, fn req ->
      assert req.url.path == "/orgs/acme/repos"
      assert URI.decode_query(req.url.query)["type"] == "public"

      HTTP.Test.json([
        %{"full_name" => "Acme/alpha", "private" => false, "url" => "http://untrusted.invalid"},
        %{"full_name" => "acme/beta", "private" => false},
        %{"full_name" => "other/repo", "private" => false},
        %{"full_name" => "acme/private", "private" => true},
        %{"full_name" => "acme/../bad", "private" => false},
        nil
      ])
    end)

    assert {:ok, page} = GithubOrganization.fetch_page(config, @now, %{}, %{})

    assert {:ok, %{entries: [a, b], skipped: 4}, cursor} =
             GithubOrganization.parse_page(config, @now, %{}, page.body)

    assert [a.url, b.url] == ["https://github.com/Acme/alpha", "https://github.com/acme/beta"]

    HTTP.Test.expect(GitHub, 2, fn req ->
      assert req.url.host == "api.github.com"
      assert req.url.path in ["/repos/Acme/alpha/releases", "/repos/acme/beta/releases"]
      HTTP.Test.json([])
    end)

    assert {:ok, first} = GithubOrganization.fetch_page(config, @now, cursor, %{})

    assert {:ok, %{entries: []}, last} =
             GithubOrganization.parse_page(config, @now, cursor, first.body)

    assert {:ok, second} = GithubOrganization.fetch_page(config, @now, last, %{})

    assert {:ok, %{entries: []}, nil} =
             GithubOrganization.parse_page(config, @now, last, second.body)

    assert {:error, :invalid_cursor} =
             GithubOrganization.fetch_page(
               config,
               @now,
               %{"work" => [["other/repo", ["releases"]]]},
               %{}
             )

    assert {:ok, %{entries: []}, nil} = GithubOrganization.parse_page(config, @now, %{}, "[]")
  end

  test "an organization cursor resumes listing after the final child; pagination uses raw length" do
    rows = for i <- 1..20, do: %{"full_name" => "acme/#{i}", "private" => i > 1}
    config = %{"organization" => "acme", "scope" => "issues"}

    assert {:ok, %{entries: [_], skipped: 19}, cursor} =
             GithubOrganization.parse_page(config, @now, %{}, JSON.encode!(rows))

    page = JSON.encode!(List.duplicate(%{"pull_request" => %{}}, 100))

    assert {:ok, %{entries: [], skipped: 0}, %{"page" => 2} = next} =
             GithubOrganization.parse_page(config, @now, cursor, page)

    assert {:ok, %{skipped: 1}, %{"listing" => 2} = listing} =
             GithubOrganization.parse_page(config, @now, next, "[{}]")

    HTTP.Test.expect(GitHub, fn req ->
      assert URI.decode_query(req.url.query)["page"] == "2"
      HTTP.Test.json([])
    end)

    assert {:ok, _} = GithubOrganization.fetch_page(config, @now, listing, %{})
  end

  test "authenticated discussions use the configured token only at request time and retain cursor state" do
    {:ok, _} = Settings.put_github_token("fixture-key")
    config = Map.merge(@single, %{"scope" => "discussions", "access" => "authenticated"})

    response = %{
      data: %{
        repository: %{
          discussions: %{
            nodes: [
              %{
                number: 37,
                title: "Type inference",
                body: "Examples",
                author: %{login: "reader"},
                category: %{name: "Ideas"}
              },
              nil
            ],
            pageInfo: %{hasNextPage: true, endCursor: "end-next"}
          }
        }
      }
    }

    metadata = JSON.encode!(Map.put(project(), "has_discussions", true))
    assert {:ok, _, cursor} = GithubRepository.parse_page(config, @now, %{}, metadata)

    HTTP.Test.expect(GitHub, fn req ->
      assert req.method == :post
      assert req.url.host == "api.github.com" and req.url.path == "/graphql"
      assert HTTP.Headers.get(req.headers, "authorization") == "Bearer fixture-key"

      assert %{"variables" => %{"owner" => "elixir-lang", "name" => "elixir", "after" => nil}} =
               JSON.decode!(req.body)

      HTTP.Test.json(response)
    end)

    assert {:ok, page} = GithubRepository.fetch_page(config, @now, cursor, %{})

    assert {:ok, %{entries: [entry], skipped: 1}, %{"after" => "end-next"} = next} =
             GithubRepository.parse_page(config, @now, cursor, page.body)

    assert entry.item_kind == "software_discussion" and entry.item_attributes["number"] == 37
    assert entry.item_attributes["category"] == "Ideas"
    refute JSON.encode!(next) =~ "fixture-key"

    HTTP.Test.expect(GitHub, fn req ->
      assert JSON.decode!(req.body)["variables"]["after"] == "end-next"
      HTTP.Test.json(%{errors: [%{type: "RATE_LIMITED", message: "token detail"}]})
    end)

    assert {:error, {:rate_limited, 60}} = GithubRepository.fetch_page(config, @now, next, %{})

    assert {:ok, %{entries: []}, nil} =
             GithubRepository.parse_page(
               config,
               @now,
               next,
               JSON.encode!(%{
                 data: %{
                   repository: %{discussions: %{nodes: [], pageInfo: %{hasNextPage: false}}}
                 }
               })
             )
  end

  test "GitLab.com projects use encoded paths and optional files do not break pagination" do
    config = %{"project" => "h5bp/html5-boilerplate"}
    [repo] = JSON.decode!(fixture("gitlab-projects"))

    HTTP.Test.expect(Forge, 5, fn req ->
      assert req.url.host == "gitlab.com"
      assert HTTP.Headers.get(req.headers, "authorization") == nil
      root = "/api/v4/projects/h5bp%2Fhtml5-boilerplate"
      assert String.starts_with?(req.url.path, root)

      case String.replace_prefix(req.url.path, root, "") do
        "" ->
          HTTP.Test.json(repo)

        "/repository/files/README.md/raw" ->
          HTTP.Test.text("# Sample project")

        "/repository/files/CHANGELOG.md/raw" ->
          HTTP.Test.status(404)

        "/releases" ->
          HTTP.Test.json([
            %{
              tag_name: "feature/test",
              description: "New release",
              released_at: "2016-04-05T21:40:50.169Z"
            },
            nil
          ])

        "/issues" ->
          HTTP.Test.response(200, fixture("gitlab-issues"))
      end
    end)

    {sets, nil} =
      Enum.map_reduce(1..5, %{}, fn _, cursor ->
        assert {:ok, page} = GitlabProject.fetch_page(config, @now, cursor, %{})
        assert {:ok, result, next} = GitlabProject.parse_page(config, @now, cursor, page.body)
        {result, next}
      end)

    assert [
             %{entries: [project]},
             %{entries: [readme]},
             %{entries: []},
             %{entries: [release], skipped: 1},
             %{entries: [issue]}
           ] = sets

    assert project.external_id == "gitlab.com/h5bp/html5-boilerplate"
    assert project.details.attributes["stars"] == 1
    assert readme.item_attributes["filename"] == "README.md"
    assert issue.item_attributes["author"] == "root"
    assert issue.item_attributes["labels"] == ["Release"]
    assert release.url == "https://gitlab.com/h5bp/html5-boilerplate/-/releases/feature%2Ftest"
    assert release.published_at == ~U[2016-04-05 21:40:50Z]
    assert {:error, :invalid_repository} = GitlabProject.parse_page(config, @now, %{}, "{}")
  end

  test "GitLab group discovery accepts subgroups and rejects private and unrelated projects" do
    config = %{"group" => "org/team"}
    [repo] = JSON.decode!(fixture("gitlab-projects"))

    HTTP.Test.expect(Forge, fn req ->
      assert req.url.path == "/api/v4/groups/org%2Fteam/projects"

      assert %{"with_shared" => "false", "include_subgroups" => "true", "visibility" => "public"} =
               URI.decode_query(req.url.query)

      HTTP.Test.json([
        %{repo | "path_with_namespace" => "org/team/nested/repo"},
        repo,
        nil,
        %{repo | "path_with_namespace" => "org/team/secret", "visibility" => "private"}
      ])
    end)

    assert {:ok, page} = GitlabGroup.fetch_page(config, @now, %{}, %{})

    assert {:ok, %{entries: [entry], skipped: 3}, nil} =
             GitlabGroup.parse_page(config, @now, %{}, page.body)

    assert entry.external_id == "gitlab.com/org/team/nested/repo"
    assert {:ok, %{entries: []}, nil} = GitlabGroup.parse_page(config, @now, %{}, "[]")
    assert {:error, :invalid_response} = GitlabGroup.parse_page(config, @now, %{}, "{")
  end

  test "optional 404s do not suppress permission failures or broken source metadata" do
    config = Map.put(@single, "scope", "files")

    assert {:ok, _, next} =
             GithubRepository.parse_page(config, @now, %{}, JSON.encode!(project()))

    HTTP.Test.expect(GitHub, fn _ -> HTTP.Test.status(403) end)
    assert {:error, {:http_status, 403}} = GithubRepository.fetch_page(config, @now, next, %{})
    HTTP.Test.expect(GitHub, fn _ -> HTTP.Test.status(404) end)
    assert {:error, :not_found} = GithubRepository.fetch_page(config, @now, %{}, %{})

    assert {:error, :invalid_repository} =
             GithubRepository.parse_page(
               config,
               @now,
               %{},
               ~s({"full_name":"nobody/wrong","private":false})
             )

    assert {:error, :invalid_response} = GithubRepository.parse_page(config, @now, %{}, "[]")

    assert {:ok, %{entries: [], skipped: 1}, _} =
             GithubRepository.parse_page(config, @now, next, <<0>>)
  end

  test "deep project paths and long release tags use bounded, stable identifiers" do
    config = %{"group" => "acme", "scope" => "all"}

    repos =
      for i <- 1..20,
          do: %{
            "path_with_namespace" => "acme/" <> String.duplicate("x", 225) <> "/#{i}",
            "visibility" => "public"
          }

    assert {:ok, %{entries: projects}, work} =
             GitlabGroup.parse_page(config, @now, %{}, JSON.encode!(repos))

    assert length(projects) == 20
    assert byte_size(JSON.encode!(work)) <= 8192
    assert {:ok, _, changelog} = GitlabGroup.parse_page(config, @now, work, "")
    assert {:ok, _, releases} = GitlabGroup.parse_page(config, @now, changelog, "")
    tag = String.duplicate("LONG", 50)
    body = JSON.encode!([%{tag_name: tag}, %{tag_name: String.downcase(tag)}])

    assert {:ok, %{entries: [entry, other]}, _} =
             GitlabGroup.parse_page(config, @now, releases, body)

    assert byte_size(entry.external_id) <= 255
    assert entry.external_id != other.external_id

    assert {:ok, %{entries: [^entry, ^other]}, _} =
             GitlabGroup.parse_page(config, @now, releases, body)
  end

  test "authenticated sources never silently fall back to public" do
    config = Map.put(@single, "access", "authenticated")
    assert {:error, :github_token_required} = GithubRepository.fetch_page(config, @now, %{}, %{})
    {:ok, _} = Settings.put_github_token("fixture-key")

    HTTP.Test.expect(GitHub, fn req ->
      assert HTTP.Headers.get(req.headers, "authorization") == "Bearer fixture-key"
      assert HTTP.Headers.get(req.headers, "if-none-match") == nil

      HTTP.Test.response(200, JSON.encode!(Map.put(project(), "private", true)), [
        {"etag", "private"}
      ])
    end)

    assert {:ok, page} = GithubRepository.fetch_page(config, @now, %{}, %{"etag" => "old"})
    assert page.validators == %{}

    assert {:ok, %{entries: [item]}, _} =
             GithubRepository.parse_page(config, @now, %{}, page.body)

    assert item.item_attributes["collector_access"] == "authenticated"

    assert {:error, :invalid_repository} =
             GithubRepository.parse_page(@single, @now, %{}, page.body)
  end
end
