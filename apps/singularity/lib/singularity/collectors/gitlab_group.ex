defmodule Singularity.Collectors.GitlabGroup do
  @moduledoc "Public projects and optional activity in a GitLab.com group and its subgroups."
  use Singularity.Collectors.Forge.Source,
    provider: :gitlab,
    field: :group,
    kind: "gitlab_group",
    label: "GitLab group"
end
