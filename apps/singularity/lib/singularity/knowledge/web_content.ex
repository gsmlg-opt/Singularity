defmodule Singularity.Knowledge.WebContent do
  @moduledoc """
  Web references can be saved offline. Fetches are limited to configured DNS
  hosts, with a validated public address pinned for the entire request.
  """
  alias Singularity.Collector.HTTP, as: CollectorHTTP

  @name ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*\.[a-z]{2,63}\z/
  @noise "script, style, iframe, noscript, nav, form, aside, footer, template, svg, [hidden], [aria-hidden=true]"

  def normalize(url) when is_binary(url) and byte_size(url) <= 4096 do
    value = String.trim(url)

    with false <- Regex.match?(~r/[\s\\\p{Cc}]/u, value),
         {:ok, %URI{host: host, userinfo: nil} = uri} when is_binary(host) <- URI.new(value),
         true <- {uri.scheme, uri.port} in [{"https", 443}, {"http", 80}],
         host = String.downcase(host),
         true <- byte_size(host) <= 253 and Regex.match?(@name, host) do
      path = if uri.path in [nil, ""], do: "/", else: uri.path
      {:ok, URI.to_string(%{uri | host: host, path: path, fragment: nil})}
    else
      _ -> {:error, :invalid_url}
    end
  end

  def normalize(_), do: {:error, :invalid_url}

  def allowed?(url) do
    URI.parse(url).host in Application.get_env(:singularity, :web_content_hosts, [])
  end

  def key(url), do: :crypto.hash(:sha256, url) |> Base.encode16(case: :lower)

  def get(url, type) do
    with {:ok, page} <- get_page(url, type, DateTime.utc_now(), %{}), do: {:ok, page.body}
  end

  def get_page(url, type, now, validators) do
    adapter = Application.get_env(:singularity, __MODULE__, [])[:adapter]

    with {:ok, url} <- normalize(url),
         true <- allowed?(url),
         {:ok, address} <- address(URI.parse(url).host, adapter) do
      CollectorHTTP.get(url, validators,
        headers: headers(type),
        adapter: adapter,
        connect_address: address,
        now: now
      )
    else
      false -> {:error, :host_not_allowed}
      {:error, _reason} = error -> error
    end
  end

  defp headers(type) do
    accept =
      case type do
        :feed -> "application/rss+xml, application/atom+xml, application/xml, text/xml"
        :article -> "text/html, application/xhtml+xml"
      end

    [{"user-agent", "Singularity"}, {"accept", accept}, {"accept-encoding", "identity"}]
  end

  # Test adapters must never trigger external DNS. Production uses a single
  # address family and never asks the HTTP client to re-resolve the name.
  defp address(_host, {HTTP.Test, _}), do: {:ok, nil}

  defp address(host, _adapter) do
    with {:ok, addresses} <- :inet.getaddrs(String.to_charlist(host), :inet),
         address when is_tuple(address) <- Enum.find(addresses, &public_address?/1) do
      {:ok, address}
    else
      _ -> {:error, :no_public_address}
    end
  end

  @doc false
  def public_address?({a, _, _, _}) when a in [0, 10, 127] or a >= 224, do: false
  def public_address?({100, b, _, _}) when b in 64..127, do: false
  def public_address?({169, 254, _, _}), do: false
  def public_address?({172, b, _, _}) when b in 16..31, do: false
  def public_address?({192, 0, c, _}) when c in [0, 2], do: false
  def public_address?({192, 88, 99, _}), do: false
  def public_address?({192, 168, _, _}), do: false
  def public_address?({198, b, _, _}) when b in [18, 19], do: false
  def public_address?({198, 51, 100, _}), do: false
  def public_address?({203, 0, 113, _}), do: false
  def public_address?({_, _, _, _}), do: true
  def public_address?(_), do: false

  def extract(url) do
    with {:ok, html} <- get(url, :article), do: parse_article(html)
  end

  def parse_article(html) do
    with true <- String.valid?(html),
         {:ok, nodes} <- Floki.parse_document(html),
         nodes = Floki.filter_out(nodes, @noise),
         main when not is_nil(main) <-
           Enum.find_value(["article", "main", "[role=main]", "body"], fn selector ->
             nodes |> Floki.find(selector) |> List.first()
           end),
         text when text != "" <- body_text(main) do
      title = first_text(main, "h1") || first_text(nodes, "title")
      {:ok, %{title: title, content: text}}
    else
      _ -> {:error, :no_article}
    end
  end

  defp first_text(node, selector) do
    case node |> Floki.find(selector) |> List.first() do
      nil -> nil
      element -> element |> text() |> String.slice(0, 512) |> nonempty()
    end
  end

  defp nonempty(""), do: nil
  defp nonempty(value), do: value

  defp body_text(main) do
    case Floki.find(main, "p, pre, h2, h3, h4, blockquote, li") do
      [] ->
        text(main)

      blocks ->
        blocks
        |> Enum.map(&text/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n\n")
    end
  end

  def strip_html(value) do
    case Floki.parse_fragment(value) do
      {:ok, nodes} -> nodes |> Floki.filter_out(@noise) |> text()
      _ -> ""
    end
  end

  defp text(node) do
    node
    |> Floki.text(sep: " ")
    |> String.replace(<<0>>, "")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end
end
