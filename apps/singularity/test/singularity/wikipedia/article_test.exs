defmodule Singularity.Wikipedia.ArticleTest do
  use ExUnit.Case, async: true
  alias Singularity.Wikipedia.Article

  # Reduced from the API example, with synthetic text, citation and revision.
  # https://enterprise.wikimedia.com/api/structured-contents/
  @path Path.expand("../../fixtures/wikipedia/article.ndjson", __DIR__)
  defp fixture, do: @path |> File.read!() |> JSON.decode!()

  test "keeps structured content and projects nested sections in reading order" do
    row = File.read!(@path)
    article = Article.parse!(row)

    assert article.page_id == 255_083
    assert article.title == "Josephine Baker"
    assert article.revision_id == 1_234_567_890
    assert article.qid == "Q151972"
    assert article.payload == JSON.decode!(row)
    assert article.body =~ "She danced in Paris."

    assert [
             %{title: "Abstract", text: abstract},
             %{title: "Career"},
             %{title: "Films", text: "• La Sirène des tropiques\n\n• Zouzou"}
           ] = Article.sections(article.payload)

    assert article.abstract == abstract

    assert [%{label: "Performance archive", url: "https://example.org/archive"}] =
             Article.references(article.payload)
  end

  test "minimal rows retain the abstract and do not invent a Wikidata identifier" do
    row = fixture() |> Map.take(~w(name identifier is_part_of version abstract))
    article = Article.parse!(JSON.encode!(row))
    assert article.body == row["abstract"]
    assert article.qid == nil
    assert Article.sections(row) == []
    assert Article.references(row) == []
  end

  test "project, namespace, IDs, title and malformed subtrees are validated" do
    for line <- ["", "[", "{}", "[]", "null"] do
      assert_raise ArgumentError, fn -> Article.parse!(line) end
    end

    for bad <- [
          %{"identifier" => -1},
          %{"identifier" => 1.0},
          %{"version" => %{"identifier" => "23"}},
          %{"version" => %{"identifier" => 0}},
          %{"identifier" => 9_223_372_036_854_775_808},
          %{"is_part_of" => nil},
          %{"is_part_of" => %{"identifier" => "enwiktionary"}},
          %{"in_language" => %{"identifier" => "invalid"}},
          %{"namespace" => %{"identifier" => 10}},
          %{"name" => "  "},
          %{"name" => "a\0b"},
          %{"sections" => [%{"type" => "section", "has_parts" => "bad"}]}
        ] do
      line = fixture() |> Map.merge(bad) |> JSON.encode!()
      assert_raise ArgumentError, fn -> Article.parse!(line) end
    end
  end

  test "missing citation metadata and unsafe links are plain labels" do
    rows = [
      %{"identifier" => "one", "url" => "file:///tmp/file"},
      %{
        "identifier" => "two",
        "metadata" => %{"title" => "Book", "url" => "https://user@example.com/"}
      },
      %{"identifier" => "three", "url" => "javascript:alert(1)"}
    ]

    assert [%{label: "one", url: nil}, %{label: "Book", url: nil}, %{label: "three", url: nil}] =
             Article.references(%{"references" => rows})
  end
end
