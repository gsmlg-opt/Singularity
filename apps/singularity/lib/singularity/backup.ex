defmodule Singularity.Backup do
  @moduledoc """
  Offline logical snapshots of a single Singularity database and its original files.

  Stop all writers first. Restores require a fresh data directory and either a
  fresh schema or an empty schema already migrated to exactly the same version.
  Use only trusted, private snapshots. SHA-256 checks detect accidental damage.
  """

  alias Singularity.{DataDir, Repo}
  alias Singularity.System.Events

  @tables ~w(settings sources items item_labels item_observations item_sources fetch_runs
             item_changes item_links item_versions collection_bodies collection_pages collection_members
             wikipedia_snapshots wikipedia_articles wikipedia_members)
  @directories ~w(documents published-books)
  @format "singularity/1"
  @settings ~w(theme seeded_trending_daily_languages)
  @query_opts [log: false, timeout: :infinity]

  @doc "Entry point for bin/backup. No application workers or seeds are started."
  def run! do
    Application.load(:singularity)
    action = System.fetch_env!("SINGULARITY_BACKUP_ACTION")
    path = System.fetch_env!("SINGULARITY_BACKUP_PATH")

    {:ok, result, _} =
      Ecto.Migrator.with_repo(Repo, fn _repo ->
        case action do
          "create" -> create(path)
          "verify" -> verify(path)
          "restore" -> restore(path)
        end
      end)

    case result do
      {:ok, counts} ->
        IO.puts("Completed #{action} with #{counts.rows} rows and #{counts.files} files.")

      {:error, reason} ->
        raise "Could not #{action} Singularity snapshot (#{inspect(reason)})"
    end
  end

  @doc "Write a new, private directory. Existing destinations are never reused."
  def create(destination) do
    result =
      protect(fn ->
        root = Path.expand(destination)
        separate!(root)

        new_directory(root, fn ->
          for name <- @directories, do: File.mkdir!(Path.join(root, name))

          Repo.transact(
            fn ->
              # A single transaction with SHARE locks keeps the tables consistent
              # across all cursors without depending on a connection's isolation mode.
              lock!(@tables, "SHARE")
              check_urls!()
              tables = Map.new(@tables, fn table -> {table, export_table(root, table)} end)
              assets = copy_assets(DataDir.root(), root)

              manifest = %{
                "format" => @format,
                "schema" => schema(),
                "tables" => tables,
                "assets" => assets
              }

              File.write!(Path.join(root, "manifest.json"), Jason.encode!(manifest), [
                :exclusive,
                :sync
              ])

              {:ok, counts(manifest)}
            end,
            @query_opts
          )
        end)
      end)

    Events.record!("create", result)
  end

  @doc "Verify a trusted snapshot in place without importing rows or copying assets."
  def verify(source) do
    result =
      protect(fn ->
        root = Path.expand(source)
        manifest = read_manifest!(root)
        ensure!(manifest["schema"] == schema(), :schema_mismatch)

        for table <- @tables do
          actual =
            root
            |> regular!(table <> ".jsonl")
            |> File.stream!()
            |> Enum.reduce(initial(), fn line, state -> add(state, line) end)
            |> finish()

          ensure!(actual == manifest["tables"][table], :checksum_mismatch)
        end

        assets =
          root
          |> regular!("items.jsonl")
          |> File.stream!()
          |> Enum.reduce(initial(), fn line, state ->
            case Jason.decode!(line) do
              %{"kind" => kind, "external_id" => digest, "attributes" => attrs}
              when kind in ["document", "published_book"] ->
                asset(state, root, nil, kind, digest, attrs)

              %{"kind" => _} ->
                state
            end
          end)
          |> finish()

        ensure!(assets == manifest["assets"], :checksum_mismatch)
        {:ok, counts(manifest)}
      end)

    Events.record!("verify", result)
  end

  @doc "Restore to an empty instance. Reject mismatched migrations or damaged data."
  def restore(source) do
    protect(fn ->
      root = Path.expand(source)
      manifest = read_manifest!(root)

      data = Path.expand(DataDir.root())

      with_empty_data(data, fn ->
        migrate_fresh_schema!()
        ensure!(manifest["schema"] == schema(), :schema_mismatch)

        Repo.transact(
          fn ->
            tables =
              @tables ++ ["styx_jobs", "agent_tokens", "agent_access_events", "operation_events"]

            lock!(tables, "ACCESS EXCLUSIVE")

            for table <- tables do
              ensure!(rows("SELECT 1 FROM #{table} LIMIT 1") == [], :database_not_empty)
            end

            for table <- @tables do
              import_table(root, table, manifest["tables"][table])
            end

            check_urls!()

            ensure!(
              rows("SELECT 1 FROM settings WHERE NOT (key = ANY($1::text[])) LIMIT 1", [@settings]) ==
                [],
              :forbidden_setting
            )

            ensure!(copy_assets(root, data) == manifest["assets"], :checksum_mismatch)
            reset_interrupted_work!()

            for table <- @tables do
              [[next]] = rows("SELECT coalesce(max(id), 0) + 1 FROM #{table}")
              # Unlike setval, RESTART rolls back with the data on transaction failure.
              rows("ALTER SEQUENCE #{table}_id_seq RESTART WITH #{next}")
            end

            Events.record!("restore", {:ok, counts(manifest)})
          end,
          @query_opts
        )
      end)
    end)
  end

  defp read_manifest!(root) do
    separate!(root)
    directory!(root)
    manifest = root |> regular!("manifest.json") |> File.read!() |> Jason.decode!()
    ensure!(manifest["format"] == @format, :invalid_snapshot)
    ensure!(Enum.sort(Map.keys(manifest["tables"])) == Enum.sort(@tables), :invalid_snapshot)
    for name <- @directories, do: directory!(Path.join(root, name))

    manifest
  end

  defp migrate_fresh_schema! do
    # An older migration clears v1 data. Never run migrations on an existing
    # schema when restoring, even when it happens to look empty.
    case rows(
           "SELECT 1 FROM information_schema.tables WHERE table_schema = current_schema() LIMIT 1"
         ) do
      [] -> Ecto.Migrator.run(Repo, :up, all: true)
      _ -> :ok
    end
  end

  defp schema do
    rows("SELECT version FROM schema_migrations ORDER BY version") |> List.flatten()
  end

  defp lock!(tables, mode), do: rows("LOCK TABLE #{Enum.join(tables, ", ")} IN #{mode} MODE")

  defp counts(manifest) do
    total = Enum.sum(for {_table, entry} <- manifest["tables"], do: entry["count"])
    %{rows: total, files: manifest["assets"]["count"]}
  end

  defp reset_interrupted_work! do
    for field <- ["metadata_status", "extraction_status"] do
      rows("""
      UPDATE items SET attributes = jsonb_set(attributes, '{#{field}}', '"failed"')
      WHERE attributes->>'#{field}' = 'pending'
      """)
    end

    rows("""
    UPDATE sources SET download = NULL WHERE kind = 'wikipedia'
      AND download->>'state' IN ('queued','downloading','cancelling')
    """)

    rows("""
    UPDATE fetch_runs SET status = 'failed', error = 'Interrupted before backup',
                          finished_at = timezone('utc', now())
    WHERE status = 'running'
    """)
  end

  # Never export application credentials, job arguments or raw errors. The
  # source config currently supports identifiers, scope, access mode and feed URLs.
  defp check_urls! do
    ensure!(
      rows("""
        SELECT 1 FROM sources
        WHERE (config - ARRAY['language', 'since', 'user', 'url', 'repo', 'organization', 'project', 'group', 'scope', 'access', 'package']::text[]) <> '{}'::jsonb
        LIMIT 1
      """) == [],
      :unsupported_source_config
    )

    ensure!(
      rows("""
        SELECT 1 FROM (
          SELECT url FROM items
          UNION ALL SELECT config->>'url' FROM sources
          UNION ALL SELECT attributes->>'feed' FROM item_observations
          UNION ALL SELECT raw->>'guid' FROM item_observations
        ) u
        WHERE url ~* '^[a-z]+://[^/?#[:space:]]*:[^/?#[:space:]]*@'
           OR url ~* '[?&]([^=&]*token|api[_-]?key|secret|password|auth|signature|sig|x-amz-signature)='
        LIMIT 1
      """) == [],
      :credential_in_url
    )
  end

  defp columns(table) do
    rows(
      """
      SELECT quote_ident(column_name)
      FROM information_schema.columns
      WHERE table_schema = current_schema() AND table_name = $1 AND is_generated = 'NEVER'
      ORDER BY ordinal_position
      """,
      [table]
    )
    |> List.flatten()
  end

  defp export_table(root, table) do
    fields =
      Enum.map_join(columns(table), ", ", fn field ->
        if field in ["error", "details_error"], do: "NULL::text AS #{field}", else: field
      end)

    {filter, params} =
      if table == "settings",
        do: {"WHERE key = ANY($1::text[])", [@settings]},
        else: {"", []}

    query =
      "SELECT row_to_json(r)::text FROM (SELECT #{fields} FROM #{table} #{filter} ORDER BY id) r"

    File.open!(Path.join(root, table <> ".jsonl"), [:write, :binary, :exclusive], fn io ->
      stream(
        query,
        params,
        if(table in ["collection_bodies", "wikipedia_articles"], do: 1, else: 8)
      )
      |> Enum.reduce(initial(), fn [line], state ->
        bytes = [line, "\n"]
        :ok = IO.binwrite(io, bytes)
        add(state, bytes)
      end)
      |> finish()
    end)
  end

  defp import_table(root, table, expected) do
    fields = Enum.join(columns(table), ", ")

    query = """
    INSERT INTO #{table} (#{fields})
    SELECT #{fields} FROM json_populate_record(NULL::#{table}, $1::text::json)
    """

    actual =
      root
      |> regular!(table <> ".jsonl")
      |> File.stream!()
      |> Enum.reduce(initial(), fn line, state ->
        rows(query, [line])
        add(state, line)
      end)
      |> finish()

    ensure!(actual == expected, :checksum_mismatch)
  end

  # All paths come from known kinds, validated digests and enumerated extensions.
  # The manifest never supplies file paths, SQL identifiers or statements.
  defp copy_assets(source, target) do
    stream(
      """
      SELECT kind, external_id, jsonb_build_object(
        'format', attributes->>'format',
        'cover', attributes->>'cover',
        'cover_sha256', attributes->>'cover_sha256'
      )
      FROM items WHERE kind IN ('document', 'published_book') ORDER BY id
      """,
      []
    )
    |> Enum.reduce(initial(), fn [kind, digest, attrs], state ->
      asset(state, source, target, kind, digest, attrs)
    end)
    |> finish()
  end

  defp asset(state, source, target, kind, digest, attrs) do
    ensure!(Regex.match?(~r/\A[a-f0-9]{64}\z/, digest), :invalid_digest)

    case kind do
      "document" ->
        copy_asset(state, source, target, "documents", digest, digest)

      "published_book" ->
        format = attrs["format"] || "epub"
        cover = attrs["cover"]
        ensure!(format in ["epub", "pdf"] and cover in [nil, "jpg", "png"], :invalid_format)

        state =
          copy_asset(state, source, target, "published-books", digest <> "." <> format, digest)

        if cover,
          do:
            copy_asset(
              state,
              source,
              target,
              "published-books",
              digest <> "." <> cover,
              attrs["cover_sha256"]
            ),
          else: state
    end
  end

  defp copy_asset(state, source, target, dir, name, original_hash) do
    directory!(source)
    from = source |> Path.join(dir) |> directory!() |> regular!(name)
    relative = Path.join(dir, name)

    digest =
      if is_nil(target) do
        hash_file(from, nil)
      else
        File.open!(
          Path.join(target, relative),
          [:write, :binary, :exclusive],
          &hash_file(from, &1)
        )
      end

    ensure!(is_nil(original_hash) or digest == original_hash, :checksum_mismatch)
    add(state, [relative, 0, digest, 0])
  end

  defp hash_file(from, io) do
    from
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), fn bytes, hash ->
      if io, do: :ok = IO.binwrite(io, bytes)
      :crypto.hash_update(hash, bytes)
    end)
    |> hex_digest()
  end

  defp initial, do: {0, :crypto.hash_init(:sha256)}

  defp add({count, hash}, bytes), do: {count + 1, :crypto.hash_update(hash, bytes)}

  defp finish({count, hash}), do: %{"count" => count, "sha256" => hex_digest(hash)}

  defp hex_digest(hash), do: hash |> :crypto.hash_final() |> Base.encode16(case: :lower)

  defp stream(query, params, max_rows \\ 8) do
    Repo
    |> Ecto.Adapters.SQL.stream(query, params, [max_rows: max_rows] ++ @query_opts)
    |> Stream.flat_map(& &1.rows)
  end

  defp rows(query, params \\ []), do: Repo.query!(query, params, @query_opts).rows

  defp separate!(path) do
    data = Path.expand(DataDir.root())

    ensure!(
      path != data and not String.starts_with?(path, data <> "/") and
        not String.starts_with?(data, path <> "/"),
      :overlapping_paths
    )
  end

  defp with_empty_data(data, fun) do
    case File.lstat(data) do
      {:error, :enoent} ->
        new_directory(data, fn -> new_asset_directories(data, fun) end)

      {:ok, %{type: :directory}} ->
        ensure!(File.ls!(data) == [], :data_not_empty)
        new_asset_directories(data, fun)

      _ ->
        fail!(:invalid_data_directory)
    end
  end

  defp new_asset_directories(data, fun) do
    new_directory(Path.join(data, "documents"), fn ->
      new_directory(Path.join(data, "published-books"), fun)
    end)
  end

  defp new_directory(path, fun) do
    case File.mkdir(path) do
      :ok ->
        try do
          File.chmod!(path, 0o700)

          case fun.() do
            {:ok, _} = result -> result
            {:error, reason} -> fail!(reason)
          end
        catch
          kind, reason ->
            File.rm_rf(path)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      {:error, :eexist} ->
        fail!(:destination_exists)

      {:error, reason} ->
        fail!(reason)
    end
  end

  defp directory!(path) do
    ensure!(match?({:ok, %{type: :directory}}, File.lstat(path)), :invalid_directory)
    path
  end

  defp regular!(directory, name) do
    path = Path.join(directory, name)
    ensure!(match?({:ok, %{type: :regular}}, File.lstat(path)), :invalid_file)
    path
  end

  defp protect(fun) do
    fun.()
  rescue
    error in File.Error -> {:error, error.reason}
    _error in Jason.DecodeError -> {:error, :invalid_snapshot}
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :database_error}
    _error -> {:error, :invalid_snapshot}
  catch
    {:backup, reason} -> {:error, reason}
  end

  defp ensure!(true, _reason), do: :ok
  defp ensure!(false, reason), do: fail!(reason)
  defp fail!(reason), do: throw({:backup, reason})
end
