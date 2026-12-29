defmodule Singularity.Collectors.GithubRepository do
  @moduledoc "A GitHub repository, optionally including files, releases, issues and discussions."
  use Singularity.Collectors.Forge.Source,
    provider: :github,
    field: :repo,
    kind: "github_repository",
    label: "GitHub repository"
end
