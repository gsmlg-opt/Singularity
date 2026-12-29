defmodule Singularity.Knowledge.BookMetadataWorker do
  @moduledoc "Extracts bibliographic metadata, cover and text of an uploaded book."

  use Styx.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [keys: [:item_id], states: :incomplete, period: :infinity]

  alias Singularity.Knowledge
  alias Singularity.Knowledge.{BookPDF, Epub}

  @impl Styx.Worker
  def perform(%Styx.Job{args: %{"item_id" => item_id}}) do
    case Knowledge.get_book(item_id) do
      nil -> {:cancel, :book_not_found}
      book -> extract(book)
    end
  end

  defp extract(book) do
    extractor = if book.attributes["format"] == "pdf", do: BookPDF, else: Epub

    with {:ok, path, _filename} <- Knowledge.book_file(book),
         {:ok, fields} <- extractor.extract(path) do
      {:ok, _book} = Knowledge.update_book_metadata(book, "ready", fields)
      :ok
    else
      {:error, reason} ->
        {:ok, _book} = Knowledge.update_book_metadata(book, "failed")
        {:error, reason}
    end
  end
end
