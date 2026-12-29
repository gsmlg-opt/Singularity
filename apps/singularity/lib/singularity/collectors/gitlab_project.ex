defmodule Singularity.Collectors.GitlabProject do
  @moduledoc "A public project on GitLab.com."
  use Singularity.Collectors.Forge.Source,
    provider: :gitlab,
    field: :project,
    kind: "gitlab_project",
    label: "GitLab project"
end
