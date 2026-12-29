# GitHub and GitLab collection

## Source configuration

Each source has a daily default schedule. Enter the namespace path without the URL, arguments or percent encoding. Hosts are fixed to GitHub.com and GitLab.com. A GitLab namespace may include subgroups, with at most 240 bytes of ASCII path text in total.

| Source kind | Required field | Example | Default scope | Queue |
| --- | --- | --- | --- | --- |
| `github_repository` | `repo` | `elixir-lang/elixir` | `all` | `github_api` |
| `github_organization` | `organization` | `elixir-lang` | `metadata` | `github_api` |
| `gitlab_project` | `project` | `group/team/project` | `all` | `gitlab_api` |
| `gitlab_group` | `group` | `group/team` | `metadata` | `gitlab_api` |

Every scope collects project metadata. Select `files`, `releases`, `issues` or GitHub `discussions` to add individual resources. Select `all` for every supported resource available at the configured access level. On an organization or group any scope beyond metadata also follows newly discovered members in the same run. GitLab includes subgroups and excludes shared projects.

GitLab sources support public data only. These GitHub sources default to `access=public` and omit saved credentials even if a token exists in Settings. Public `all` omits discussions. To fetch discussions, save a GitHub token with the necessary read permissions and choose `access=authenticated`. Authenticated requests fail without a token. This opt-in can collect private repositories, draft releases, issues and their raw responses for anyone with access to the instance or backups. Use a narrowly scoped token and review access before enabling it. Removing a token does not purge previously collected material.

## What gets stored

| Knowledge kind | Content |
| --- | --- |
| `software_project` | Canonical host and path shared with other project sources, description, topics, repository statistics and dates |
| `software_file` | GitHub's preferred README or GitLab's root README.md, plus root CHANGELOG.md on the default branch |
| `software_release` | Case-sensitive tag, release notes, author, publication date and available draft or prerelease flags |
| `software_issue` | Open and closed issues with title, body, number, labels, state, author and available comment count |
| `software_discussion` | GitHub discussion post, category, author and comment count |

The collector indexes each text resource separately and records its parent repository in the attributes. Missing conventional files advance the cursor. GitHub pull requests, confidential GitLab issues, comment threads and release binaries are excluded from the extracted records. Raw pages retain the successful API responses for replay, including unselected fields. Absence from one scan does not remove historical records.

## Recovery and limits

A queue turn fetches one API page. Directory pages hold up to 20 projects. The cursor keeps validated member paths, stage names and offsets so a resumed scan finishes the current member list before moving on. Only fixed API endpoints are requested. REST pages are limited to 16 MiB with up to 100 releases or issues and page numbers up to 10,000. GitHub Discussions uses a 2 MiB GraphQL response limit and 20 posts per page. The framework's run limits also apply.

Directory and REST activity listings can change while a run is in progress. Stable item keys collapse duplicates, and a later run can pick up missed entries. For large namespaces, start with metadata, then subscribe to individual projects for higher-volume activity.
