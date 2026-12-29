defmodule Singularity.Knowledge.BookPDF do
  @moduledoc false

  alias Singularity.Documents
  alias Singularity.Knowledge.{BookFiles, BookISBN}

  def validate(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, 5)) do
      {:ok, "%PDF-"} -> :ok
      _ -> {:error, :invalid_pdf}
    end
  end

  def extract(path) do
    with {:ok, result} <-
           Documents.extract(path, mime_type: "application/pdf", max_bytes: BookFiles.max_bytes()) do
      metadata = result.metadata

      author =
        metadata["authors"]
        |> List.wrap()
        |> Enum.filter(&is_binary/1)
        |> Enum.join(", ")
        |> BookFiles.clean_text(512)

      content = String.replace(result.content, <<0>>, "")

      fields = %{
        "title" => result.title && BookFiles.clean_text(result.title, 512),
        "author" => author,
        "isbn" => BookISBN.normalize(metadata["isbn"]) || BookISBN.find(content),
        "content" => content,
        "content_locations" => Map.get(result, :content_locations, []),
        "cover_bytes" => cover(path)
      }

      {:ok, Map.reject(fields, fn {k, v} -> is_nil(v) or (k != "content" and v == "") end)}
    end
  end

  # The optional JPEG thumbnail never prevents text extraction.
  defp cover(path) do
    with command when is_binary(command) <- System.find_executable("pdftoppm"),
         {<<255, 216, 255, _::binary>> = jpeg, 0} <-
           System.cmd(
             command,
             ~w(-q -f 1 -l 1 -scale-to 480 -singlefile -jpeg) ++ [Path.expand(path)]
           ) do
      jpeg
    else
      _ -> nil
    end
  rescue
    ErlangError -> nil
  end
end
