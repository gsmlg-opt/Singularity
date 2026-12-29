defmodule Singularity.Collectors.NpmPackage do
  @moduledoc "Public npm packuments, including scoped package names."
  use Singularity.Collectors.Package,
    kind: :npm_package,
    registry: "npm",
    label: "npm package",
    field: "Package name (e.g. @types/node)"

  defp normalize(name) when byte_size(name) <= 214 do
    Package.identity(name, ~r/\A(?:@[a-z0-9~-][a-z0-9._~-]*\/)?[a-zA-Z0-9~-][a-zA-Z0-9._~-]*\z/)
  end

  defp normalize(_), do: nil

  defp endpoint(name, cursor) when cursor == %{} do
    encoded = String.replace(name, "/", "%2F")
    "https://registry.npmjs.org/#{encoded}"
  end

  defp endpoint(_, _), do: nil

  defp parse(name, cursor, body) when cursor == %{} do
    with {:ok,
          %{"name" => ^name, "dist-tags" => %{"latest" => version}, "versions" => rows} = pkg}
         when is_map(rows) <- JSON.decode(body),
         true <- Package.version?(version),
         %{"version" => ^version} = selected <- rows[version],
         ^name <- Map.get(selected, "name", name),
         true <-
           Enum.all?(
             ~w(dependencies optionalDependencies peerDependencies),
             &is_map(Map.get(selected, &1, %{}))
           ) do
      dates = Package.map(pkg["time"])

      versions =
        for {v, %{"version" => release} = release_data} <- rows,
            v == release,
            Package.version?(v),
            Map.get(release_data, "name", name) == name,
            do: v

      versions = Enum.sort_by(versions, &{Package.text(dates[&1], 40) || "", &1}, :desc)

      repository =
        case selected["repository"] || pkg["repository"] do
          %{"url" => url} -> url
          url -> url
        end

      data =
        Package.metadata("npm", name, version, versions,
          description: selected["description"] || pkg["description"],
          license: selected["license"] || pkg["license"],
          published: dates[version],
          repository: repository,
          homepage: selected["homepage"] || pkg["homepage"],
          docs: selected["docs"] || pkg["docs"]
        )

      deps =
        for {field, suffix} <- [
              {"dependencies", ""},
              {"peerDependencies", " (peer)"},
              {"optionalDependencies", " (optional)"}
            ],
            {dep, constraint} <- Package.map(selected[field]),
            do: {dep, if(is_binary(constraint), do: constraint <> suffix)}

      Package.finish(
        data,
        "https://www.npmjs.com/package/#{name}",
        Package.dependencies(deps, & &1),
        map_size(rows) - length(versions)
      )
    else
      _ -> :error
    end
  end

  defp parse(_, _, _), do: :error
end
