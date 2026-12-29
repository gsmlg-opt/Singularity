defmodule Singularity.Knowledge.BookFiles do
  @moduledoc false

  alias Singularity.DataDir
  alias Singularity.Knowledge.Epub

  @directory "published-books"
  @max_bytes 1000 * 1024 * 1024

  def max_bytes, do: @max_bytes

  def prepare(path, filename, mode) do
    with {:ok, %File.Stat{type: :regular, size: size}} <- File.stat(path),
         :ok <- check_size(size, mode),
         :ok <- Epub.validate(path) do
      digest =
        path
        |> File.stream!(65_536)
        |> Enum.reduce(:crypto.hash_init(:sha256), fn chunk, hash ->
          :crypto.hash_update(hash, chunk)
        end)
        |> :crypto.hash_final()
        |> Base.encode16(case: :lower)

      title =
        filename
        |> String.replace("\\", "/")
        |> Path.basename()
        |> Path.rootname()
        |> clean_text(200)

      title = if title == "", do: "EPUB #{String.slice(digest, 0, 12)}", else: title
      {:ok, %{digest: digest, title: title, filename: title <> ".epub"}}
    else
      {:ok, %File.Stat{}} -> {:error, :invalid_epub}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error in File.Error -> {:error, error.reason}
  end

  defp check_size(size, :upload) when size > @max_bytes, do: {:error, :too_large}
  defp check_size(_size, _mode), do: :ok

  def stage(source, digest, mode, callback) do
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    staged = path(DataDir.path!(@directory), digest) <> "." <> nonce <> ".part"

    try do
      with :ok <- transfer(source, staged, mode), do: callback.(staged)
    after
      File.rm(staged)
    end
  rescue
    error in File.Error -> {:error, error.reason}
  end

  defp transfer(source, staged, :staged) do
    case File.rename(source, staged) do
      {:error, :exdev} -> File.cp(source, staged)
      result -> result
    end
  end

  defp transfer(source, staged, :upload), do: File.cp(source, staged)

  def publish(staged, digest), do: File.rename(staged, path(Path.dirname(staged), digest))

  def candidates do
    dir = DataDir.path!(@directory)

    for name <- File.ls!(dir),
        [_, digest, suffix] <-
          Regex.scan(~r/\A([a-f0-9]{64})\.epub((?:\.[A-Za-z0-9_-]{16}\.part)?)\z/, name) do
      {digest, Path.join(dir, name), suffix != ""}
    end
  end

  def orphan_status(path, cleanup, cutoff) do
    case File.lstat(path, time: :posix) do
      {:ok, %{type: :regular, mtime: mtime}} when cleanup == true and mtime < cutoff ->
        case File.rm(path) do
          :ok -> :removed
          error -> error
        end

      {:ok, %{type: :regular}} ->
        :unreferenced

      _other ->
        :keep
    end
  end

  def locate(digest) do
    path = path(Path.join(DataDir.root(), @directory), digest)
    if File.regular?(path), do: {:ok, path}, else: {:error, :enoent}
  end

  defp path(directory, digest), do: Path.join(directory, digest <> ".epub")

  def clean_text(text, length) do
    text |> String.replace(~r/\p{Cc}/u, " ") |> String.trim() |> String.slice(0, length)
  end
end
