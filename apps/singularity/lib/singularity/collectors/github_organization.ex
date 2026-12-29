defmodule Singularity.Collectors.GithubOrganization do
  @moduledoc "Discover repositories and optionally follow their activity on GitHub."
  use Singularity.Collectors.Forge.Source,
    provider: :github,
    field: :organization,
    kind: "github_organization",
    label: "GitHub organization"
end
