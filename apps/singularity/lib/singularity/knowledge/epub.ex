defmodule Singularity.Knowledge.Epub do
  @moduledoc "Reads the OPF, cover and bounded spine text directly from an EPUB archive."

  alias Singularity.Knowledge.{BookFiles, BookISBN}

  @max_chapter_bytes 4 * 1024 * 1024
  @max_book_bytes 32 * 1024 * 1024
  @max_chapters 4096

  @mimetype "application/epub+zip"
  @container ~c"META-INF/container.xml"
  @metadata_limit 1024 * 1024

  def validate(path) do
    with {:ok, files} <- :zip.list_dir(String.to_charlist(path)),
         true <- has_entry?(files, @container),
         {:ok, {:ok, @mimetype}} <-
           File.open(path, [:read, :binary], &read_entry(&1, files, ~c"mimetype")) do
      :ok
    else
      _invalid -> {:error, :invalid_epub}
    end
  end

  def metadata(path), do: read(path, :metadata)
  def extract(path), do: read(path, :full)

  defp read(path, mode) do
    with {:ok, files} <- :zip.list_dir(String.to_charlist(path)),
         entries = Map.new(for {:zip_file, name, _, _, _, _} = f <- files, do: {name, f}),
         {:ok, result} <- File.open(path, [:read, :binary], &read_package(&1, entries, mode)) do
      result
    else
      _invalid -> {:error, :invalid_epub_metadata}
    end
  rescue
    _exception -> {:error, :invalid_epub_metadata}
  end

  defp read_package(file, files, mode) do
    with {:ok, container} <- read_entry(file, files, @container),
         {:ok, document} <- Floki.parse_document(container),
         [package_path | _] <- Floki.attribute(document, "rootfile", "full-path"),
         {:ok, package} <- read_entry(file, files, String.to_charlist(package_path)),
         {:ok, document} <- Floki.parse_document(package),
         [{"metadata", _, nodes} | _] <- Floki.find(document, "metadata") do
      fields = %{
        "title" => List.first(values(nodes, "title")),
        "author" => Enum.join(values(nodes, "creator"), ", "),
        "isbn" => Enum.find_value(values(nodes, "identifier"), &BookISBN.normalize/1)
      }

      fields = Map.reject(fields, fn {_key, value} -> value in [nil, ""] end)

      if mode == :metadata do
        {:ok, fields}
      else
        read_spine(file, files, package_path, document, fields)
      end
    else
      _ -> {:error, :invalid_epub_metadata}
    end
  end

  defp read_spine(file, files, package_path, document, fields) do
    manifest =
      for {"item", attrs, _} <- Floki.find(document, "manifest item"),
          item = Map.new(attrs),
          item["id"] && item["href"],
          into: %{} do
        {item["id"], Map.put(item, "entry", relative_entry(package_path, item["href"]))}
      end

    chapters =
      for id <- Floki.attribute(document, "spine itemref", "idref"),
          item = manifest[id],
          item && item["media-type"] in [nil, "application/xhtml+xml", "text/html"] do
        item["entry"]
      end

    with {:ok, text, locations} <- chapters(file, files, chapters) do
      fields =
        fields
        |> Map.put("content", text)
        |> Map.put("content_locations", locations)
        |> Map.put("cover_bytes", read_cover(file, files, manifest, document))
        |> Map.put_new_lazy("isbn", fn -> BookISBN.find(text) end)
        |> Map.reject(fn {_k, v} -> is_nil(v) end)

      {:ok, fields}
    end
  end

  # Resolve archive paths only. Never dereference URLs or materialize arbitrary ZIP paths.
  defp relative_entry(package_path, href) do
    case URI.parse(href) do
      %URI{scheme: nil, host: nil, path: path} when is_binary(path) ->
        path
        |> URI.decode()
        |> Path.expand(Path.dirname("/" <> package_path))
        |> String.trim_leading("/")
        |> String.to_charlist()

      _other ->
        nil
    end
  end

  defp read_cover(file, files, manifest, document) do
    legacy = List.first(Floki.attribute(document, "metadata meta[name=cover]", "content"))

    cover =
      Enum.find_value(manifest, fn {_id, item} ->
        if "cover-image" in String.split(item["properties"] || ""), do: item
      end) || manifest[legacy]

    with %{"entry" => entry} <- cover,
         {:ok, bytes} <- read_entry(file, files, entry, BookFiles.max_cover_bytes()) do
      bytes
    else
      _ -> nil
    end
  end

  defp chapters(_file, _files, names) when length(names) > @max_chapters,
    do: {:error, :book_too_large}

  defp chapters(file, files, names) do
    Enum.reduce_while(names, {[], [], 0, @max_book_bytes}, fn name,
                                                              {acc, locations, offset, remaining} ->
      with {:ok, source} <- read_entry(file, files, name, min(remaining, @max_chapter_bytes)),
           true <- String.valid?(source),
           {:ok, doc} <- Floki.parse_document(source) do
        text =
          doc
          |> Floki.filter_out("head, script, style, noscript, svg")
          |> Floki.text(sep: " ", style: false)
          |> String.replace(~r/[\s\x00]+/u, " ")
          |> String.trim()

        locations =
          if text == "" do
            locations
          else
            [
              %{"chapter" => chapter_title(doc, name), "offset" => offset, "page" => nil}
              | locations
            ]
          end

        # The two newlines inserted below each count as one grapheme.
        {:cont,
         {[text | acc], locations, offset + String.length(text) + 2,
          remaining - byte_size(source)}}
      else
        _ -> {:halt, {:error, :invalid_epub_chapter}}
      end
    end)
    |> case do
      {:error, _reason} = error ->
        error

      {parts, locations, _, _} ->
        {:ok, parts |> Enum.reverse() |> Enum.join("\n\n"), Enum.reverse(locations)}
    end
  end

  defp chapter_title(doc, name) do
    Enum.find_value(["h1, h2, h3, h4, h5, h6", "head title"], fn selector ->
      doc
      |> Floki.find(selector)
      |> Enum.find_value(fn node ->
        title = node |> Floki.text(sep: " ") |> BookFiles.clean_text(160)
        if title != "", do: title
      end)
    end) || name |> List.to_string() |> Path.basename() |> BookFiles.clean_text(160)
  end

  defp values(nodes, field) do
    for {tag, _, _} = node <- nodes, List.last(String.split(tag, ":")) == field do
      node |> Floki.text() |> BookFiles.clean_text(512)
    end
    |> Enum.reject(&(&1 == ""))
  end

  defp has_entry?(files, name),
    do: Enum.any?(files, &match?({:zip_file, ^name, _, _, _, _}, &1))

  defp read_entry(file, files, name, limit \\ @metadata_limit) do
    entry =
      if is_map(files),
        do: files[name],
        else: Enum.find(files, &match?({:zip_file, ^name, _, _, _, _}, &1))

    with {:zip_file, ^name, info, _, offset, packed} <- entry,
         size = elem(info, 1),
         true <- size > 0 and size <= limit and packed > 0 and packed <= limit,
         {:ok,
          <<"PK", 3, 4, _version::16, flags::little-16, method::little-16, _fields::128,
            name_size::little-16, extra_size::little-16>>} <- :file.pread(file, offset, 30),
         true <- rem(flags, 2) == 0,
         encoded_name = :unicode.characters_to_binary(name),
         {:ok, ^encoded_name} <- :file.pread(file, offset + 30, name_size),
         {:ok, bytes} when byte_size(bytes) == packed <-
           :file.pread(file, offset + 30 + name_size + extra_size, packed),
         {:ok, expanded} when byte_size(expanded) == size <- expand(method, bytes, size) do
      {:ok, expanded}
    else
      _invalid -> {:error, :invalid_entry}
    end
  end

  defp expand(0, bytes, _size), do: {:ok, bytes}

  defp expand(8, bytes, size) do
    zlib = :zlib.open()

    try do
      :ok = :zlib.inflateInit(zlib, -15)

      with {:ok, data} <- inflate(zlib, bytes, size, []),
           :ok <- :zlib.inflateEnd(zlib) do
        {:ok, data}
      end
    rescue
      ErlangError -> {:error, :invalid_deflate}
    after
      :zlib.close(zlib)
    end
  end

  defp expand(_method, _bytes, _size), do: {:error, :unsupported_compression}

  defp inflate(zlib, bytes, remaining, acc) do
    {status, output} = :zlib.safeInflate(zlib, bytes)
    size = IO.iodata_length(output)

    cond do
      size > remaining -> {:error, :invalid_entry_size}
      status == :finished -> {:ok, IO.iodata_to_binary(Enum.reverse([output | acc]))}
      true -> inflate(zlib, <<>>, remaining - size, [output | acc])
    end
  end
end
