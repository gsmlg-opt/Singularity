defmodule Singularity.Collectors.PubPackage do
  @moduledoc "Dart and Flutter package versions from the public pub.dev repository."
  use Singularity.Collectors.Package,
    kind: :pub_package,
    registry: "pub",
    label: "pub.dev package",
    field: "Dart package name (e.g. http)"

  defp normalize(name), do: Package.identity(name, ~r/\A[a-zA-Z_][a-zA-Z0-9_]{0,127}\z/)

  defp endpoint(name, cursor) when cursor == %{}, do: "https://pub.dev/api/packages/#{name}"
  defp endpoint(_, _), do: nil

  defp parse(name, cursor, body) when cursor == %{} do
    with {:ok,
          %{
            "name" => ^name,
            "latest" => %{"version" => version, "pubspec" => %{"name" => ^name} = spec} = latest,
            "versions" => rows
          }}
         when is_list(rows) <- JSON.decode(body),
         true <- Package.version?(version),
         ^version <- Map.get(spec, "version", version),
         requirements when is_map(requirements) <- spec["dependencies"] || %{} do
      versions = for %{"version" => v} <- rows, Package.version?(v), do: v

      data =
        Package.metadata("pub", name, version, Enum.reverse(versions),
          description: spec["description"],
          license: spec["license"],
          published: latest["published"],
          homepage: spec["homepage"],
          repository: spec["repository"],
          docs:
            Package.url(spec["documentation"]) ||
              "https://pub.dev/documentation/#{name}/#{version}/"
        )

      deps =
        Package.dependencies(requirements, fn
          {dep, %{"sdk" => sdk}} when is_binary(sdk) -> {dep, "sdk " <> sdk}
          {dep, %{"version" => req}} when is_binary(req) -> {dep, req}
          {dep, nil} -> {dep, "any"}
          pair -> pair
        end)

      Package.finish(
        data,
        "https://pub.dev/packages/#{name}",
        deps,
        length(rows) - length(versions)
      )
    else
      _ -> :error
    end
  end

  defp parse(_, _, _), do: :error
end
