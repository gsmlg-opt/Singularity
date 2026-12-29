defmodule Singularity.Collectors.PypiPackage do
  @moduledoc "PyPI project JSON with normalized names, release history and PEP 508 metadata."
  use Singularity.Collectors.Package,
    kind: :pypi_package,
    registry: "pypi",
    label: "PyPI package",
    field: "Project name (e.g. requests)"

  defp normalize(name) do
    if Regex.match?(~r/\A[A-Za-z0-9]([A-Za-z0-9._-]{0,126}[A-Za-z0-9])?\z/, name) do
      name |> String.downcase() |> String.replace(~r/[-_.]+/, "-")
    end
  end

  defp endpoint(name, cursor) when cursor == %{}, do: "https://pypi.org/pypi/#{name}/json"
  defp endpoint(_, _), do: nil

  defp parse(name, cursor, body) when cursor == %{} do
    with {:ok, %{"info" => %{"name" => actual, "version" => version} = info} = pkg}
         when is_binary(actual) <- JSON.decode(body),
         ^name <- normalize(actual),
         true <- Package.version?(version),
         rows when is_map(rows) <- Map.get(pkg, "releases", %{}),
         requirements when is_list(requirements) <- info["requires_dist"] || [] do
      release_dates =
        for {v, files} <- rows,
            Package.version?(v),
            is_list(files),
            into: %{},
            do: {v, published(files)}

      versions = Map.keys(release_dates) |> Enum.sort_by(&{release_dates[&1] || "", &1}, :desc)
      links = info["project_urls"]

      data =
        Package.metadata("pypi", name, version, versions,
          description: info["summary"],
          license: info["license_expression"] || info["license"],
          published: release_dates[version] || published(pkg["urls"]),
          homepage: Package.link(links, ~w(Homepage Home)) || info["home_page"],
          repository:
            Package.link(links, ["Source", "Repository", "Source Code", "Code", "GitHub"]),
          docs: Package.link(links, ~w(Documentation Docs)) || info["docs_url"]
        )

      deps =
        Package.dependencies(requirements, fn
          req when is_binary(req) ->
            case Regex.run(~r/\A([A-Za-z0-9._-]+)\s*(.*)\z/u, String.trim(req)) do
              [_, dep, ""] -> {normalize(dep), "*"}
              [_, dep, constraint] -> {normalize(dep), constraint}
              _ -> nil
            end

          _ ->
            nil
        end)

      Package.finish(
        data,
        "https://pypi.org/project/#{name}/",
        deps,
        map_size(rows) - length(versions)
      )
    else
      _ -> :error
    end
  end

  defp parse(_, _, _), do: :error

  defp published([%{"upload_time_iso_8601" => time} | _])
       when is_binary(time) and byte_size(time) <= 50, do: time

  defp published(_), do: nil
end
