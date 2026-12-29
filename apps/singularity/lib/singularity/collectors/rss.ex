defmodule Singularity.Collectors.Rss do
  @moduledoc """
  RSS and Atom feeds add articles by canonical URL. Each issue is a window,
  never a complete inventory. Articles stay when they roll off the feed.
  """

  @behaviour Singularity.Collector

  alias Singularity.Collector.{Entry, Result}
  alias Singularity.Knowledge.WebContent

  @impl true
  def kind, do: "rss"

  @impl true
  def label, do: "RSS / Atom"

  @impl true
  def queue, do: :web_content

  @impl true
  def default_interval_minutes, do: 60

  @impl true
  def config_fields do
    [%{name: :url, label: "Feed URL", type: :string, required: true, options: []}]
  end

  @impl true
  def validate_config(config) do
    case WebContent.normalize(config["url"]) do
      {:ok, url} ->
        if WebContent.allowed?(url),
          do: {:ok, %{"url" => url}},
          else: {:error, [url: "host is not configured in WEB_CONTENT_HOSTS"]}

      {:error, _} ->
        {:error, [url: "must be an HTTP or HTTPS URL on its default port"]}
    end
  end

  @impl true
  def fetch(config, now) do
    with {:ok, page} <- fetch_page(config, now, %{}, %{}),
         {:ok, result, nil} <- parse_page(config, now, %{}, page.body),
         do: {:ok, result}
  end

  @impl true
  def fetch_page(%{"url" => url}, now, _cursor, validators) do
    WebContent.get_page(url, :feed, now, validators)
  end

  @impl true
  def parse_page(%{"url" => url}, now, _cursor, body) do
    with {:ok, entries, skipped} <- parse(body, url) do
      period = now |> DateTime.to_date() |> Date.to_iso8601()
      {:ok, %Result{period: period, entries: entries, skipped: skipped}, nil}
    end
  end

  @fields ~w(title link description summary content encoded guid pubDate published updated)
  @max_items 250

  @doc "Parse feed entries without interning tag names or reading external entities."
  def parse(xml, feed_url) do
    if String.valid?(xml) and not String.contains?(xml, ["<!DOCTYPE", <<0>>]) do
      parse_xml(String.trim_trailing(xml), feed_url)
    else
      {:error, :invalid_feed}
    end
  end

  defp parse_xml(xml, feed_url) do
    initial = %{path: [], current: nil, rows: [], count: 0}

    case :xmerl_sax_parser.stream(xml, [
           :disallow_entities,
           external_entities: :none,
           event_state: initial,
           event_fun: &event/3
         ]) do
      {:ok, %{rows: rows}, ""} ->
        entries =
          for row <- Enum.reverse(rows),
              {:ok, entry} <- [entry(row, feed_url)],
              do: entry

        {:ok, Enum.uniq_by(entries, & &1.external_id), length(rows) - length(entries)}

      _ ->
        {:error, :invalid_feed}
    end
  rescue
    _error -> {:error, :invalid_feed}
  catch
    :throw, _ -> {:error, :invalid_feed}
  end

  defp event({:startDTD, _, _, _}, _, _), do: throw({:feed, "DTD not allowed"})

  defp event({:startElement, _, name, _, attrs}, _, state) do
    path = [to_string(name) | state.path]
    if length(path) > 64, do: throw({:feed, "too deeply nested"})

    current =
      case path do
        [root] when root not in ["rss", "RDF", "feed"] ->
          throw({:feed, "not a feed"})

        ["item", "channel", "rss"] ->
          %{}

        ["item", "RDF"] ->
          %{}

        ["entry", "feed"] ->
          %{}

        ["link", "entry", "feed"] ->
          atom_link(state.current, attrs)

        _ ->
          state.current
      end

    %{state | path: path, current: current}
  end

  defp event({:characters, chars}, _, %{current: row, path: [field, parent | _]} = state)
       when is_map(row) and parent in ["item", "entry"] and field in @fields do
    part = List.to_string(chars)
    %{state | current: Map.update(row, field, [part], &[part | &1])}
  end

  defp event({:endElement, _, _, _}, _, %{path: [name | rest]} = state) do
    if name in ["item", "entry"] and rest in [["channel", "rss"], ["RDF"], ["feed"]] do
      if state.count >= @max_items, do: throw({:feed, "too many entries"})

      row =
        Map.new(state.current, fn {key, pieces} ->
          {key, pieces |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()}
        end)

      %{state | path: rest, current: nil, rows: [row | state.rows], count: state.count + 1}
    else
      %{state | path: rest}
    end
  end

  defp event(_event, _location, state), do: state

  defp atom_link(row, attrs) do
    attrs = Map.new(attrs, fn {_, _, name, value} -> {to_string(name), to_string(value)} end)

    if attrs["rel"] in [nil, "alternate"] and is_binary(attrs["href"]),
      do: Map.put_new(row, "alternate", [attrs["href"]]),
      else: row
  end

  defp entry(row, feed_url) do
    link = row["alternate"] || row["link"] || guid_url(row["guid"])

    with true <- is_binary(link) and link != "",
         {:ok, url} <- WebContent.normalize(URI.merge(feed_url, link) |> URI.to_string()) do
      summary = row["summary"] || row["description"] || row["encoded"] || row["content"] || ""
      status = if WebContent.allowed?(url), do: "pending", else: "link_only"

      {:ok,
       %Entry{
         item_kind: "article",
         external_id: WebContent.key(url),
         url: url,
         title: String.slice(nonempty(row["title"]) || url, 0, 512),
         summary: summary |> WebContent.strip_html() |> String.slice(0, 1200) |> nonempty(),
         published_at: published(row["published"] || row["pubDate"] || row["updated"]),
         item_attributes: %{"extraction_status" => status},
         observation_attributes: %{"feed" => feed_url},
         raw: Map.take(row, ["guid", "title", "published", "pubDate"])
       }}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
    URI.Error -> :error
  end

  defp guid_url("http://" <> _ = url), do: url
  defp guid_url("https://" <> _ = url), do: url
  defp guid_url(_), do: nil

  defp nonempty(""), do: nil
  defp nonempty(other), do: other

  defp published(nil), do: nil

  defp published(value) do
    case DateTime.from_iso8601(value) do
      {:ok, date, _} -> DateTime.truncate(date, :second)
      _ -> rfc_date(value)
    end
  end

  @months Enum.with_index(~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec), 1) |> Map.new()
  defp rfc_date(value) do
    with [_, day, month, year, time, zone] <-
           Regex.run(
             ~r/^(?:\w{3},\s+)?(\d{1,2}) (\w{3}) (\d{4}) (\d\d:\d\d:\d\d) (GMT|UTC|[+-]\d{4})$/,
             value
           ),
         month when is_integer(month) <- @months[month],
         date = "#{year}-#{pad(to_string(month))}-#{pad(day)}",
         zone = if(zone in ["GMT", "UTC"], do: "Z", else: zone),
         {:ok, at, _} <- DateTime.from_iso8601(date <> "T" <> time <> zone) do
      at
    else
      _ -> nil
    end
  end

  defp pad(value), do: String.pad_leading(value, 2, "0")
end
