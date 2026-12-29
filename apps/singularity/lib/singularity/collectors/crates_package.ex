defmodule Singularity.Collectors.CratesPackage do
  @moduledoc "crates.io package metadata and dependencies for the current release."
  use Singularity.Collectors.Package,
    kind: :crates_package,
    registry: "crates",
    label: "crates.io package",
    field: "Crate name (e.g. serde)"

  defp normalize(name),
    do: name |> String.downcase() |> Package.identity(~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/)

  defp endpoint(name, cursor) when cursor == %{}, do: "https://crates.io/api/v1/crates/#{name}"

  defp endpoint(name, %{"phase" => "dependencies", "version" => version}),
    do: "https://crates.io/api/v1/crates/#{name}/#{version}/dependencies"

  defp endpoint(_, _), do: nil

  defp parse(name, cursor, body) when cursor == %{} do
    with {:ok, %{"crate" => %{"name" => actual} = crate, "versions" => rows}}
         when is_list(rows) and is_binary(actual) <- JSON.decode(body),
         ^name <- normalize(actual),
         version = crate["default_version"] || crate["max_stable_version"] || crate["max_version"],
         true <- Package.version?(version),
         selected when is_map(selected) <- Enum.find(rows, &match?(%{"num" => ^version}, &1)) do
      versions = for %{"num" => v} <- rows, Package.version?(v), do: v

      data =
        Package.metadata("crates", name, version, versions,
          description: crate["description"],
          license: selected["license"],
          published: selected["created_at"],
          repository: crate["repository"],
          homepage: crate["homepage"],
          docs: Package.url(crate["documentation"]) || "https://docs.rs/#{name}/#{version}/"
        )

      Package.next(data, "dependencies", length(rows) - length(versions))
    else
      _ -> :error
    end
  end

  defp parse(name, %{"phase" => "dependencies"} = cursor, body) do
    case JSON.decode(body) do
      {:ok, %{"dependencies" => rows}} when is_list(rows) ->
        deps =
          Package.dependencies(rows, fn
            %{"crate_id" => dep, "req" => req} = row when is_binary(req) ->
              flags =
                [
                  if(row["kind"] in ["build", "dev"], do: row["kind"]),
                  if(row["optional"] == true, do: "optional"),
                  Package.text(row["target"], 128)
                ]
                |> Enum.reject(&is_nil/1)

              {dep, if(flags == [], do: req, else: req <> " (" <> Enum.join(flags, ", ") <> ")")}

            _ ->
              nil
          end)

        Package.finish(cursor, "https://crates.io/crates/#{name}", deps, 0)

      _ ->
        :error
    end
  end

  defp parse(_, _, _), do: :error
end
