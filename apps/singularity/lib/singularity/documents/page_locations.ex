defmodule Singularity.Documents.PageLocations do
  @moduledoc false

  # Xberg's byte boundaries refer to the pre-rendered text. Markdown escaping
  # and omitted blank pages can change them. Align each rendered page to the
  # actual stored Markdown, allowing only whitespace between adjacent pages.
  def match_pages(text, pages, %{unit_type: :page, total_count: count})
      when is_list(pages) and is_integer(count) and count > 0 do
    pages
    |> Enum.reduce_while({text, 0, 0, []}, fn
      %{page_number: n, content: source}, {remaining, offset, previous, locations}
      when is_integer(n) and n > previous and n <= count and is_binary(source) ->
        page = clean(source)
        length = byte_size(page)

        case remaining do
          _ when page == "" ->
            {:cont, {remaining, offset, n, locations}}

          <<^page::binary-size(^length), tail::binary>> ->
            rest = String.trim_leading(tail)
            used = binary_part(remaining, 0, byte_size(remaining) - byte_size(rest))
            position = %{"offset" => offset, "page" => n, "chapter" => nil}
            {:cont, {rest, offset + String.length(used), n, [position | locations]}}

          _ ->
            {:halt, :mismatch}
        end

      _, _ ->
        {:halt, :mismatch}
    end)
    |> case do
      {"", _, _, positions} -> Enum.reverse(positions)
      _ -> []
    end
  end

  def match_pages(_text, _pages, _structure), do: []

  def clean(text), do: text |> String.replace(<<0>>, "") |> String.trim()
end
