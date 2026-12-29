# Repository collector implementation and verification

- [x] Add four source descriptors, host-specific queues, namespace validation, public defaults and explicit GitHub authentication.
- [x] Keep network requests separate from deterministic parsing. Bound the pending directory page and resume at a selected child resource, activity page or GraphQL cursor.
- [x] Emit canonical projects and searchable files, releases, issues and discussions. Keep repository identity in attributes and hash oversized child keys.
- [x] Exercise the unified collection pipeline, archive, persistence, search, visibility, group discovery, pagination, missing files, malformed responses, quota handling and credential isolation in `apps/singularity/test/singularity/collectors/forge_test.exs`.

The tests use the existing Elixir project fixture, abbreviated public elixir-lang/elixir release and issue records, GitLab examples adapted for a public project, and synthetic pagination and GraphQL responses. All HTTP calls use test adapters. For manual verification, create a public source with a small repository, trigger a run, inspect the archived pages, and search for text in its README. On a second run check for unchanged keys.

API references include [GitHub repository contents](https://docs.github.com/en/rest/repos/contents), [GitHub Discussions](https://docs.github.com/en/graphql/guides/using-the-graphql-api-for-discussions), [GitLab groups](https://docs.gitlab.com/api/groups/), [GitLab repository files](https://docs.gitlab.com/api/repository_files/), [GitLab releases](https://docs.gitlab.com/api/releases/) and [GitLab issues](https://docs.gitlab.com/api/issues/).
