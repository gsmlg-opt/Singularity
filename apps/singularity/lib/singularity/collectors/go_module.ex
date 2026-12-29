defmodule Singularity.Collectors.GoModule do
  @moduledoc """
  Public Go proxy metadata. Only the selected module's go.mod is read.
  Never download module archives, follow replacement URLs or execute Go.
  """
  use Singularity.Collectors.Package,
    kind: :go_module,
    registry: "go",
    label: "Go module",
    field: "Public module path (e.g. golang.org/x/text)"

  @version ~r/\Av[0-9]+\.[0-9]+\.[0-9]+(?:-[a-zA-Z0-9.-]+)?(?:\+incompatible)?\z/
  @segment ~r/\A[A-Za-z0-9_~-][A-Za-z0-9_~.\-]*\z/
  @host ~r/\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+\z/

  defp normalize(name) when byte_size(name) <= 240 do
    [host | parts] = String.split(name, "/")

    if Regex.match?(@host, host) and
         Enum.all?(parts, &(Regex.match?(@segment, &1) and not String.ends_with?(&1, "."))),
       do: name
  end

  defp normalize(_), do: nil

  defp escape(path) do
    Regex.replace(~r/[A-Z]/, path, fn char -> "!" <> String.downcase(char) end)
  end

  defp endpoint(name, cursor) when cursor == %{},
    do: "https://proxy.golang.org/#{escape(name)}/@latest"

  defp endpoint(name, %{"phase" => "list"}),
    do: "https://proxy.golang.org/#{escape(name)}/@v/list"

  defp endpoint(name, %{"phase" => "mod", "version" => version}) do
    if Regex.match?(@version, version),
      do: "https://proxy.golang.org/#{escape(name)}/@v/#{escape(version)}.mod"
  end

  defp endpoint(_, _), do: nil

  defp parse(name, cursor, body) when cursor == %{} do
    with {:ok, %{"Version" => version} = release} <- JSON.decode(body),
         true <- Package.version?(version) and Regex.match?(@version, version) do
      data =
        Package.metadata("go", name, version, [],
          published: release["Time"],
          docs: "https://pkg.go.dev/#{name}@#{version}",
          repository: Package.map(release["Origin"])["URL"]
        )

      Package.next(data, "list", 0)
    else
      _ -> :error
    end
  end

  defp parse(_name, %{"phase" => "list"} = cursor, body) do
    # Versions for untagged commits may only exist at @latest.
    rows = String.split(body, ~r/\r?\n/, trim: true)

    versions =
      for row <- rows,
          [v | _] <- [String.split(row)],
          Package.version?(v),
          Regex.match?(@version, v),
          do: v

    if rows == [] or versions != [] do
      Package.next(
        Package.history(cursor, Enum.sort_by(versions, &version_key/1, :desc)),
        "mod",
        length(rows) - length(versions)
      )
    else
      :error
    end
  end

  defp parse(name, %{"phase" => "mod"} = cursor, body) do
    {declared, pairs, block} =
      body
      |> String.split("\n")
      |> Enum.reduce({nil, [], false}, fn line, {path, rows, in_block} = acc ->
        tokens = line |> String.split("//", parts: 2) |> hd() |> String.split()

        case tokens do
          ["module", id] -> {unquote_word(id), rows, in_block}
          ["require", "("] -> {path, rows, true}
          ["require" | pair] -> {path, [pair | rows], in_block}
          [")"] -> {path, rows, false}
          [] -> acc
          pair when in_block -> {path, [pair | rows], true}
          _ -> acc
        end
      end)

    if declared == name and not block do
      deps =
        Package.dependencies(pairs, fn
          [dep, constraint] ->
            version = unquote_word(constraint)
            if Regex.match?(@version, version), do: {normalize(unquote_word(dep)), version}

          _ ->
            nil
        end)

      Package.finish(cursor, "https://pkg.go.dev/#{name}", deps, 0)
    else
      :error
    end
  end

  defp parse(_, _, _), do: :error

  defp unquote_word(word), do: word |> String.trim("\"") |> String.trim("`")

  defp version_key("v" <> version) do
    case Version.parse(version) do
      {:ok, v} -> {v.major, v.minor, v.patch, v.pre == [], version}
      :error -> {0, 0, 0, false, version}
    end
  end
end
