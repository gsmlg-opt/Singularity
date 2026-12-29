defmodule Singularity.Collectors.HexPackage do
  @moduledoc "Hex metadata and the selected release's dependency requirements."
  use Singularity.Collectors.Package,
    kind: :hex_package,
    registry: "hex",
    label: "Hex package",
    field: "Package name (e.g. phoenix)"

  defp normalize(name), do: Package.identity(name, ~r/\A[a-z][a-z0-9_]{0,99}\z/)

  defp endpoint(name, cursor) when cursor == %{}, do: "https://hex.pm/api/packages/#{name}"

  defp endpoint(name, %{"phase" => "release", "version" => version}),
    do: "https://hex.pm/api/packages/#{name}/releases/#{version}"

  defp endpoint(_, _), do: nil

  defp parse(name, cursor, body) when cursor == %{} do
    with {:ok, %{"name" => ^name, "releases" => rows} = pkg} when is_list(rows) <-
           JSON.decode(body),
         version = pkg["latest_stable_version"] || pkg["latest_version"],
         true <- Package.version?(version),
         release when is_map(release) <- Enum.find(rows, &match?(%{"version" => ^version}, &1)) do
      versions = for %{"version" => v} <- rows, Package.version?(v), do: v
      meta = Package.map(pkg["meta"])

      licenses =
        if is_list(meta["licenses"]),
          do: Enum.join(Enum.filter(meta["licenses"], &is_binary/1), ", ")

      data =
        Package.metadata("hex", name, version, versions,
          description: meta["description"],
          license: licenses,
          published: release["inserted_at"],
          repository: Package.link(meta["links"], ~w(GitHub GitLab Repository Source)),
          homepage: Package.link(meta["links"], ~w(Homepage Website)),
          docs:
            if(release["has_docs"] == true,
              do: "https://hexdocs.pm/#{name}/#{version}/",
              else: pkg["docs_html_url"]
            )
        )

      Package.next(data, "release", length(rows) - length(versions))
    else
      _ -> :error
    end
  end

  defp parse(name, %{"phase" => "release", "version" => version} = cursor, body) do
    with {:ok, %{"version" => ^version, "requirements" => requirements} = release}
         when is_map(requirements) <- JSON.decode(body),
         true <- Map.get(release, "package_url", endpoint(name, %{})) == endpoint(name, %{}) do
      deps =
        Package.dependencies(requirements, fn
          {dep, %{"requirement" => req} = detail} when is_binary(req) ->
            {dep, if(detail["optional"] == true, do: req <> " (optional)", else: req)}

          _ ->
            nil
        end)

      Package.finish(cursor, "https://hex.pm/packages/#{name}", deps, 0)
    else
      _ -> :error
    end
  end

  defp parse(_, _, _), do: :error
end
