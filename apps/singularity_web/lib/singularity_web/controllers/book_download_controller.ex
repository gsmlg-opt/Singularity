defmodule SingularityWeb.BookDownloadController do
  use SingularityWeb, :controller

  alias Singularity.Knowledge

  def show(conn, %{"id" => id}) do
    case Knowledge.book_file(Knowledge.get_book(id)) do
      {:ok, path, filename} ->
        type =
          if Path.extname(path) == ".pdf", do: "application/pdf", else: "application/epub+zip"

        send_download(conn, {:file, path}, filename: filename, content_type: type)

      {:error, :enoent} ->
        not_found(conn)
    end
  end

  def cover(conn, %{"id" => id}) do
    case Knowledge.book_cover(Knowledge.get_book(id)) do
      {:ok, path, mime} ->
        conn
        |> put_resp_header("x-content-type-options", "nosniff")
        |> put_resp_content_type(mime, nil)
        |> send_file(200, path)

      {:error, :enoent} ->
        not_found(conn)
    end
  end

  defp not_found(conn),
    do: conn |> put_status(:not_found) |> put_view(SingularityWeb.ErrorHTML) |> render(:"404")
end
