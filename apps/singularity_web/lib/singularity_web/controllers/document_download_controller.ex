defmodule SingularityWeb.DocumentDownloadController do
  use SingularityWeb, :controller

  alias Singularity.Knowledge

  def show(conn, %{"id" => id}) do
    case Knowledge.download_document(id) do
      {:ok, path, filename} ->
        send_download(conn, {:file, path},
          filename: filename,
          content_type: "application/octet-stream"
        )

      {:error, _} ->
        conn |> put_status(:not_found) |> put_view(SingularityWeb.ErrorHTML) |> render(:"404")
    end
  end
end
