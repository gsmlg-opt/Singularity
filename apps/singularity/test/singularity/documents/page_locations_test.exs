defmodule Singularity.Documents.PageLocationsTest do
  use ExUnit.Case, async: true

  alias Singularity.Documents.{PageLocations, XbergExtractor}

  @structure %{unit_type: :page, total_count: 3}
  @fixture Path.expand("../../fixtures/documents/physical-pages.pdf", __DIR__)

  test "real PDF respects blank physical pages and escaped Markdown" do
    assert {:ok, result} = XbergExtractor.extract(@fixture, [])
    assert result.content =~ "Crème Éclair"
    assert result.content =~ "Hello again"

    assert [
             %{"offset" => 0, "chapter" => nil, "page" => 1},
             %{"offset" => start, "chapter" => nil, "page" => 3}
           ] = Map.fetch!(result, :content_locations)

    assert String.starts_with?(String.slice(result.content, start, 11), "Hello again")
  end

  test "normalizes NULs and counts graphemes including inter-page whitespace" do
    pages = [
      %{page_number: 1, content: " A\0e\u0301👩‍👧中文\n"},
      %{page_number: 2, content: "\n"},
      %{page_number: 3, content: "末尾\n"}
    ]

    assert [%{"offset" => 0, "page" => 1}, %{"offset" => 7, "page" => 3}] =
             PageLocations.match_pages("Ae\u0301👩‍👧中文\n\n末尾", pages, @structure)
  end

  test "incomplete or inconsistent metadata never invents page citations" do
    first = %{page_number: 1, content: "first"}
    second = %{page_number: 2, content: "second"}

    for pages <- [
          nil,
          [],
          [first],
          [first, first],
          [second, first],
          [first, %{second | page_number: 4}],
          [first, %{second | content: "wrong"}]
        ] do
      assert [] = PageLocations.match_pages("first\nsecond", pages, @structure)
    end
  end
end
