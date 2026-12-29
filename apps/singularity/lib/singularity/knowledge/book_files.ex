defmodule Singularity.Knowledge.BookFiles do
  @moduledoc false

  alias Singularity.DataDir
  alias Singularity.Knowledge.{BookPDF, Epub}

  @directory "published-books"
  @max_bytes 1000 * 1024 * 1024

  def max_bytes, do: @max_bytes
  def max_cover_bytes, do: 8 * 1024 * 1024

  def prepare(path, filename, mode) do
    format = filename |> Path.extname() |> String.downcase() |> String.trim_leading(".")

    with {:ok, %File.Stat{type: :regular, size: size}} <- File.stat(path),
         :ok <- check_size(size, mode),
         :ok <- validate(path, format) do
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

      title =
        if title == "", do: "#{String.upcase(format)} #{String.slice(digest, 0, 12)}", else: title

      {:ok, %{digest: digest, title: title, filename: title <> "." <> format, format: format}}
    else
      {:ok, %File.Stat{}} -> {:error, :invalid_epub}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error in File.Error -> {:error, error.reason}
  end

  defp validate(path, "epub"), do: Epub.validate(path)
  defp validate(path, "pdf"), do: BookPDF.validate(path)
  defp validate(_path, _format), do: {:error, :invalid_format}

  defp check_size(size, :upload) when size > @max_bytes, do: {:error, :too_large}
  defp check_size(_size, _mode), do: :ok

  def stage(source, %{digest: digest, format: format}, mode, callback) do
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    staged = path(DataDir.path!(@directory), digest, format) <> "." <> nonce <> ".part"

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

  def publish(staged, %{digest: digest, format: format}),
    do: File.rename(staged, path(Path.dirname(staged), digest, format))

  def save_cover(digest, bytes) do
    with format when is_binary(format) <- cover_type(bytes),
         true <- byte_size(bytes) <= max_cover_bytes() do
      target = path(DataDir.path!(@directory), digest, format)

      staged =
        target <>
          "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false) <> ".part"

      try do
        with :ok <- File.write(staged, bytes, [:exclusive]),
             :ok <- File.rename(staged, target) do
          {:ok, format}
        end
      after
        File.rm(staged)
      end
    else
      _ -> :none
    end
  end

  defp cover_type(<<255, 216, 255, _::binary>>), do: "jpg"
  defp cover_type(<<137, "PNG", 13, 10, 26, 10, _::binary>>), do: "png"
  defp cover_type(_other), do: nil

  def candidates do
    dir = DataDir.path!(@directory)

    for name <- File.ls!(dir),
        [_, digest, suffix] <-
          Regex.scan(
            ~r/\A([a-f0-9]{64})\.(?:epub|pdf|jpg|png)((?:\.[A-Za-z0-9_-]{16}\.part)?)\z/,
            name
          ) do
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

  def locate(digest, format) when format in ~w(epub pdf jpg png) do
    path = path(Path.join(DataDir.root(), @directory), digest, format)
    if File.regular?(path), do: {:ok, path}, else: {:error, :enoent}
  end

  def locate(_digest, _format), do: {:error, :enoent}

  defp path(directory, digest, format) do
    if not Regex.match?(~r/\A[a-f0-9]{64}\z/, digest), do: raise(ArgumentError, "Invalid digest")
    Path.join(directory, digest <> "." <> format)
  end

  def clean_text(text, length) do
    text |> String.replace(~r/\p{Cc}/u, " ") |> String.trim() |> String.slice(0, length)
  end
end
