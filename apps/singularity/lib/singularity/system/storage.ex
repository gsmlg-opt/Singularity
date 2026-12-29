defmodule Singularity.System.Storage do
  @moduledoc false
  alias Singularity.{DataDir, Repo}

  @digest ~r/\A[a-f0-9]{64}\z/
  @book ~r/\A([a-f0-9]{64})\.(epub|pdf|jpg|png)\z/
  @max_issues 100

  # Read only lightweight identifiers from Postgres. Do not hold a transaction
  # or check out a pooled connection during filesystem operations.
  def scan do
    expected =
      Repo.query!("""
      SELECT id, kind, external_id, attributes->>'format', attributes->>'cover', attributes->>'cover_sha256'
      FROM items WHERE kind IN ('document','published_book')
      """).rows
      |> Enum.flat_map(&references/1)
      |> Map.new()

    root = Path.expand(DataDir.root())
    report = %{checked: 0, bytes: 0, legacy_covers: 0, issue_count: 0, issues: []}

    report =
      Enum.reduce(expected, report, fn {path, {id, hash}}, acc ->
        case path do
          {:invalid, id} -> issue(acc, :invalid, "##{id}", id)
          _ -> inspect_reference(acc, root, path, id, hash)
        end
      end)

    report =
      Enum.reduce(["documents", "published-books"], report, fn dir, acc ->
        case directory(root, dir) do
          {:ok, path} -> scan_orphans(path, dir, expected, acc)
          {:error, :enoent} -> acc
          _ -> issue(acc, :unsafe, dir, nil)
        end
      end)

    %{report | issues: Enum.reverse(report.issues)}
  end

  defp references([id, kind, digest, format, cover, cover_hash]) do
    format = format || "epub"

    cond do
      not Regex.match?(@digest, digest) ->
        [{{:invalid, id}, {id, nil}}]

      kind == "document" ->
        [{"documents/" <> digest, {id, digest}}]

      format not in ["epub", "pdf"] or cover not in [nil, "jpg", "png"] ->
        [{{:invalid, id}, {id, nil}}]

      true ->
        key = "published-books/" <> digest <> "."
        files = [{key <> format, {id, digest}}]
        if cover, do: [{key <> cover, {id, cover_hash}} | files], else: files
    end
  end

  defp inspect_reference(acc, root, path, id, hash) do
    [dir, name] = Path.split(path)

    with {:ok, base} <- directory(root, dir),
         file = Path.join(base, name),
         {:ok, %{type: :regular, size: bytes}} <- File.lstat(file) do
      acc = %{acc | checked: acc.checked + 1, bytes: acc.bytes + bytes}

      case check(file, hash) do
        :ok -> acc
        :legacy -> %{acc | legacy_covers: acc.legacy_covers + 1}
        error -> issue(acc, error, path, id)
      end
    else
      {:error, :enoent} -> issue(acc, :missing, path, id)
      _ -> issue(acc, :unsafe, path, id)
    end
  end

  defp check(file, nil) do
    # Older releases stored only a format, so only verify its signature.
    case {Path.extname(file), File.open(file, [:read, :binary], &IO.binread(&1, 8))} do
      {".png", {:ok, <<137, "PNG", 13, 10, 26, 10>>}} -> :legacy
      {".jpg", {:ok, <<255, 216, 255, _::binary>>}} -> :legacy
      _ -> :corrupt
    end
  end

  defp check(file, hash) do
    actual =
      file
      |> File.stream!(65_536)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    if actual == hash, do: :ok, else: :corrupt
  rescue
    _ in [File.Error, IO.StreamError] -> :unsafe
  end

  defp scan_orphans(path, dir, expected, acc) do
    case File.ls(path) do
      {:ok, names} ->
        Enum.reduce(names, acc, fn name, acc ->
          key = dir <> "/" <> name

          if recognized(dir, name) && not Map.has_key?(expected, key) do
            case File.lstat(Path.join(path, name), time: :posix) do
              {:ok, %{type: :regular, size: bytes, mtime: mtime}} ->
                status = if old?(mtime), do: :orphan, else: :recent
                issue(%{acc | bytes: acc.bytes + bytes}, status, key, nil)

              _ ->
                issue(acc, :unsafe, key, nil)
            end
          else
            acc
          end
        end)

      _ ->
        issue(acc, :unsafe, dir, nil)
    end
  end

  defp recognized("documents", name) do
    if Regex.match?(@digest, name), do: {"document", name}
  end

  defp recognized("published-books", name) do
    case Regex.run(@book, name) do
      [_, digest, _] -> {"published_book", digest}
      _ -> nil
    end
  end

  defp recognized(_, _), do: nil

  defp old?(mtime), do: mtime < System.os_time(:second) - 86_400

  defp issue(report, status, key, id) do
    issues =
      if report.issue_count < @max_issues do
        [%{status: status, key: key, id: id} | report.issues]
      else
        report.issues
      end

    %{report | issue_count: report.issue_count + 1, issues: issues}
  end

  defp directory(root, dir) do
    with {:ok, %{type: :directory}} <- File.lstat(root),
         path = Path.join(root, dir),
         {:ok, %{type: :directory}} <- File.lstat(path) do
      {:ok, path}
    else
      {:error, :enoent} -> {:error, :enoent}
      _ -> {:error, :unsafe}
    end
  end

  # Revalidate every property. A scan alone never authorizes a later move.
  # A very short NOWAIT lock excludes both original upload transactions and
  # cover updates. Busy tables cause a retry prompt rather than blocking writes.
  def quarantine(key) when is_binary(key) and byte_size(key) < 100 do
    with [dir, name] <- String.split(key, "/"),
         {kind, digest} <- recognized(dir, name) do
      Repo.transact(fn ->
        Repo.query!("LOCK TABLE items IN SHARE MODE NOWAIT")

        referenced =
          Repo.query!(
            """
            SELECT id FROM items WHERE kind=$1 AND external_id=$2
            AND ($1 = 'document' OR ($2 || '.' || coalesce(attributes->>'format','epub'))=$3
                 OR ($2 || '.' || (attributes->>'cover'))=$3) LIMIT 1
            """,
            [kind, digest, name]
          )

        root = Path.expand(DataDir.root())

        with [] <- referenced.rows,
             {:ok, path} <- directory(root, dir),
             file = Path.join(path, name),
             {:ok, %{type: :regular, mtime: mtime}} <- File.lstat(file, time: :posix),
             true <- old?(mtime),
             :ok <- move(root, file, name) do
          {:ok, :quarantined}
        else
          _ -> {:error, :unavailable}
        end
      end)
    else
      _ -> {:error, :invalid}
    end
  rescue
    e in Postgrex.Error ->
      if e.postgres[:code] == :lock_not_available,
        do: {:error, :busy},
        else: reraise(e, __STACKTRACE__)
  end

  def quarantine(_), do: {:error, :invalid}

  defp move(root, file, name) do
    with result when result in [:ok, {:error, :eexist}] <-
           File.mkdir(Path.join(root, "quarantine")),
         {:ok, path} <- directory(root, "quarantine"),
         unique = Path.join(path, Base.url_encode64(:crypto.strong_rand_bytes(18))),
         :ok <- File.mkdir(unique),
         :ok <- File.chmod(unique, 0o700) do
      File.rename(file, Path.join(unique, name))
    end
  end
end
