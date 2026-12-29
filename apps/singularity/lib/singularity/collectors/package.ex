defmodule Singularity.Collectors.Package do
  @moduledoc """
  Per-package subscriptions. Each registry implements its own identifier rules,
  fixed request paths and pure parser. Multi-request sources retain a bounded
  projection in the cursor and write a single entry after the last response.
  """
  alias Singularity.Collector.{Entry, Result}
  alias Singularity.Collector.HTTP, as: CollectorHTTP
  alias Singularity.Knowledge.WebContent

  @max_body 16 * 1024 * 1024
  @max_dependencies 200
  @max_versions 128

  defmacro __using__(opts) do
    quote do
      @behaviour Singularity.Collector
      alias Singularity.Collectors.Package
      @kind unquote(opts[:kind])
      @registry unquote(opts[:registry])
      @label unquote(opts[:label])

      @impl true
      def kind, do: Atom.to_string(@kind)
      @impl true
      def label, do: @label
      @impl true
      def queue, do: @kind
      @impl true
      def default_interval_minutes, do: 360
      @impl true
      def config_fields do
        [
          %{
            name: :package,
            label: unquote(opts[:field]),
            type: :string,
            required: true,
            options: []
          }
        ]
      end

      @impl true
      def validate_config(config) do
        with %{"package" => raw} when is_binary(raw) and byte_size(raw) <= 512 <- config,
             true <- String.valid?(raw),
             name when is_binary(name) <- normalize(String.trim(raw)) do
          {:ok, %{"package" => name}}
        else
          _ -> {:error, [package: "is not a valid " <> @label <> " identifier"]}
        end
      end

      @impl true
      def fetch_page(config, now, cursor, validators) do
        with {:ok, %{"package" => name}} <- validate_config(config),
             :ok <- Package.check_cursor(cursor, @registry, name),
             url when is_binary(url) <- endpoint(name, cursor) do
          Package.request(__MODULE__, url, now, validators)
        else
          _ -> {:error, :invalid_package_request}
        end
      end

      @impl true
      def parse_page(config, now, cursor, body) do
        with {:ok, %{"package" => name}} <- validate_config(config),
             :ok <- Package.check_cursor(cursor, @registry, name),
             true <- Package.valid_body?(body) do
          parse(name, cursor, body) |> Package.result(now)
        else
          _ -> {:error, :invalid_package_response}
        end
      end
    end
  end

  def request(collector, url, now, validators) do
    accept =
      if collector == Singularity.Collectors.PubPackage,
        do: "application/vnd.pub.v2+json",
        else: "*/*"

    adapter = Application.get_env(:singularity, collector, [])[:adapter]

    CollectorHTTP.get(url, validators,
      headers: [
        {"accept", accept},
        {"user-agent", "Singularity (+https://github.com/gsmlg-opt/Singularity)"}
      ],
      adapter: adapter,
      now: now,
      limit: @max_body
    )
  end

  def valid_body?(body),
    do:
      is_binary(body) and byte_size(body) <= @max_body and
        String.valid?(body) and not String.contains?(body, <<0>>)

  def check_cursor(cursor, _registry, _name) when cursor == %{}, do: :ok

  def check_cursor(
        %{
          "registry" => registry,
          "package" => name,
          "version" => version,
          "versions" => [version | _] = versions,
          "phase" => phase
        },
        registry,
        name
      )
      when is_binary(phase) do
    if length(versions) <= @max_versions and Enum.all?(versions, &version?/1),
      do: :ok,
      else: :error
  end

  def check_cursor(_, _, _), do: :error

  # A release selected by a registry may become one path component. Restrict
  # the alphabet before interpolation and build hosts from constants only.
  def version?(v) do
    is_binary(v) and byte_size(v) in 1..128 and
      Regex.match?(~r/\A[0-9A-Za-z][0-9A-Za-z.!_+\-]*\z/, v)
  end

  def identity(value, pattern), do: if(Regex.match?(pattern, value), do: value)

  def map(value) when is_map(value), do: value
  def map(_), do: %{}

  def url("git+https://" <> rest), do: url("https://" <> rest)

  def url(value) when is_binary(value) and byte_size(value) <= 384 do
    with {:ok, link} <- WebContent.normalize(value),
         %URI{query: nil} <- URI.parse(link) do
      link
    else
      _ -> nil
    end
  end

  def url(_), do: nil

  def link(links, keys), do: Enum.find_value(keys, &url(map(links)[&1]))

  def text(value, limit) when is_binary(value) do
    # Limit by bytes, then drop a partial trailing code point.
    sample = if byte_size(value) <= limit, do: value, else: binary_part(value, 0, limit)

    cleaned =
      sample
      |> String.replace_invalid("")
      |> String.replace(~r/[\p{C}\s]+/u, " ")
      |> String.trim()

    if cleaned != "", do: cleaned
  end

  def text(_, _), do: nil

  def timestamp(time) when is_binary(time) and byte_size(time) <= 50 do
    case DateTime.from_iso8601(time) do
      {:ok, date, _} -> DateTime.truncate(date, :second)
      _ -> nil
    end
  end

  def timestamp(_), do: nil

  def metadata(registry, name, version, versions, fields) do
    %{
      "registry" => registry,
      "package" => name,
      "version" => version,
      "description" => text(fields[:description], 768),
      "homepage" => url(fields[:homepage]),
      "repository" => url(fields[:repository]),
      "docs" => url(fields[:docs]),
      "license" => text(fields[:license], 128),
      "published" => if(timestamp(fields[:published]), do: fields[:published])
    }
    |> Map.reject(fn {_, v} -> is_nil(v) end)
    |> history(versions)
  end

  # Always retain the selected release, then the ordered history that fits
  # the cursor budget. The full registry response stays in the raw archive.
  def history(%{"version" => version} = data, versions) do
    unique = Enum.uniq([version | versions])

    {selected, _} =
      unique
      |> Enum.take(@max_versions)
      |> Enum.reduce_while({[], 0}, fn v, {acc, size} ->
        next = size + byte_size(v) + 3
        if next <= 3072, do: {:cont, {[v | acc], next}}, else: {:halt, {acc, size}}
      end)

    Map.merge(data, %{
      "versions" => Enum.reverse(selected),
      "versions_total" => length(unique),
      "versions_truncated" => length(selected) < length(unique)
    })
  end

  def dependencies(rows, parse) do
    {deps, skipped} =
      Enum.reduce(rows, {%{}, 0}, fn row, {acc, skipped} ->
        case parse.(row) do
          {name, constraint}
          when is_binary(name) and is_binary(constraint) and
                 byte_size(name) in 1..256 and byte_size(constraint) in 1..512 ->
            clean = text(constraint, 512)

            if clean && Regex.match?(~r/\A[a-zA-Z0-9@_][a-zA-Z0-9._+@~\/-]*\z/, name) do
              {Map.update(acc, name, [clean], &[clean | &1]), skipped}
            else
              {acc, skipped + 1}
            end

          _ ->
            {acc, skipped + 1}
        end
      end)

    visible = deps |> Enum.sort() |> Enum.take(@max_dependencies)

    projected =
      Map.new(visible, fn {name, constraints} ->
        {name, constraints |> Enum.uniq() |> Enum.sort() |> Enum.join(" / ") |> text(512)}
      end)

    {%{
       "dependencies" => projected,
       "dependencies_total" => map_size(deps),
       "dependencies_truncated" => map_size(deps) > @max_dependencies
     }, skipped}
  end

  def next(attrs, phase, skipped), do: {:next, Map.put(attrs, "phase", phase), skipped}

  def finish(attrs, url, {deps, bad}, skipped) do
    attrs = Map.merge(Map.delete(attrs, "phase"), deps)
    {summary, attrs} = Map.pop(attrs, "description")
    {published, attrs} = Map.pop(attrs, "published")
    raw = Map.take(attrs, ~w(registry package version))

    entry = %Entry{
      item_kind: "software_package",
      external_id: attrs["registry"] <> ":" <> attrs["package"],
      title: attrs["package"],
      url: url,
      summary: summary,
      published_at: timestamp(published),
      item_attributes: attrs,
      observation_attributes: raw,
      raw: raw,
      content: content(attrs),
      labels: ["registry:" <> attrs["registry"]]
    }

    {:done, entry, skipped + bad}
  end

  defp content(attrs) do
    deps = attrs["dependencies"] |> Enum.sort() |> Enum.map(fn {k, v} -> "- #{k} #{v}" end)

    links =
      for key <- ~w(license repository docs homepage), value = attrs[key], do: "#{key}  #{value}"

    lines =
      ["#{attrs["registry"]} / #{attrs["package"]} @ #{attrs["version"]}"] ++
        links ++
        ["Versions  " <> Enum.join(attrs["versions"], ", ")] ++
        if(deps == [], do: [], else: ["Dependencies" | deps])

    Enum.join(lines, "\n")
  end

  def result({:next, cursor, skipped}, now) do
    if byte_size(JSON.encode!(cursor)) <= 8192 do
      {:ok, %Result{period: Date.to_iso8601(DateTime.to_date(now)), skipped: skipped}, cursor}
    else
      {:error, :package_cursor_too_large}
    end
  end

  def result({:done, entry, skipped}, now) do
    {:ok,
     %Result{period: Date.to_iso8601(DateTime.to_date(now)), entries: [entry], skipped: skipped},
     nil}
  end

  def result(_, _), do: {:error, :invalid_package_response}
end
