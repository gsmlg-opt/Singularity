defmodule Singularity.BackupTest do
  use Singularity.DataCase, async: false
  import Singularity.Fixtures

  alias Singularity.{Backup, DataDir, Settings}
  alias Singularity.Knowledge.Item

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    previous = DataDir.root()
    on_exit(fn -> Application.put_env(:singularity, :data_dir, previous) end)
    set_data(Path.join(tmp_dir, "input"))
    File.mkdir!(DataDir.root())
    Repo.query!("SAVEPOINT before_fixture", [], sandbox_subtransaction: false)
    {:ok, path: Path.join(tmp_dir, "snapshot"), output: Path.join(tmp_dir, "output")}
  end

  test "round trips source history, links, versions and binaries without credentials or jobs",
       %{path: path, output: output} do
    source = source_fixture(kind: "github_stars", config: %{"user" => "acme"})
    run = fetch_run_fixture(source, status: "running", error: "private-error")
    project = project_fixture(instruction: "first", details_error: "private-error")
    observation_fixture(project, source)
    item_change_fixture(run, project)
    label_fixture(project, "favorite", "manual")
    Repo.query!("UPDATE items SET instruction = 'revised' WHERE id=$1", [project.id])

    Repo.query!(
      "INSERT INTO item_sources(item_id, source_id, added_at, inserted_at, updated_at) VALUES ($1, $2, now(), now(), now())",
      [project.id, source.id]
    )

    doc = original("document", "Document bytes")
    book = original("published_book", "EPUB bytes")

    Repo.query!("INSERT INTO item_links(from_id, to_id, inserted_at) VALUES ($1, $2, now())", [
      project.id,
      book.id
    ])

    {:ok, _} = Settings.put_theme("moonlight")
    {:ok, _} = Settings.put_github_token("private-token")
    {:ok, _} = Settings.put("unrelated", "private-setting")
    {:ok, _} = Singularity.Collection.enqueue(source.id)

    assert {:ok, %{files: 3} = counts} = Backup.create(path)
    refute File.exists?(Path.join(path, "styx_jobs.jsonl"))

    for file <- Path.wildcard(Path.join(path, "*.jsonl")) do
      refute File.read!(file) =~ "private-"
    end

    refute File.read!(Path.join(path, "items.jsonl")) =~ "search_terms"

    empty_target(output)
    assert {:ok, ^counts} = Backup.restore(path)
    assert [%{operation: "restore", success: true}] = Singularity.System.status().backups
    assert Settings.theme() == "moonlight"
    assert Settings.get("github_token") == nil
    assert Settings.get("unrelated") == nil
    assert Repo.aggregate(Styx.Job, :count) == 0
    assert Repo.get!(Item, project.id).instruction == "revised"
    assert [[1, "first"]] = Repo.query!("SELECT revision, instruction FROM item_versions").rows
    assert [[from_id, to_id]] = Repo.query!("SELECT from_id, to_id FROM item_links").rows
    assert {from_id, to_id} == {project.id, book.id}
    assert [["favorite"]] = Repo.query!("SELECT name FROM item_labels").rows
    assert [["failed"]] = Repo.query!("SELECT status FROM fetch_runs").rows

    for table <- ["item_sources", "item_observations", "item_changes"] do
      assert [[1]] = Repo.query!("SELECT count(*) FROM #{table}").rows
    end

    assert Repo.get!(Item, doc.id).attributes["extraction_status"] == "failed"
    assert Repo.get!(Item, book.id).attributes["metadata_status"] == "failed"
    assert File.read!(Path.join([output, "documents", doc.external_id])) == "Document bytes"

    assert File.read!(Path.join([output, "published-books", book.external_id <> ".epub"])) ==
             "EPUB bytes"

    assert File.read!(Path.join([output, "published-books", book.external_id <> ".jpg"])) ==
             "Cover"

    assert project_fixture().id > book.id
  end

  test "refuses existing backup, data or database without overwriting anything",
       %{path: path, output: output} do
    book = original("published_book", "Original")
    assert {:ok, _} = Backup.create(path)
    assert {:error, :destination_exists} = Backup.create(path)
    assert {:error, :data_not_empty} = Backup.restore(path)
    set_data(output)
    assert {:error, :database_not_empty} = Backup.restore(path)
    assert Repo.get!(Item, book.id).external_id == book.external_id
    refute File.exists?(output)
  end

  test "rejects damaged binaries, including derived covers, and rolls back inserted rows", %{
    path: path,
    output: output
  } do
    book = original("published_book", "Original")
    assert {:ok, _} = Backup.create(path)
    empty_target(output)
    cover = Path.join([path, "published-books", book.external_id <> ".jpg"])
    File.write!(cover, "broken cover")
    assert {:error, :checksum_mismatch} = Backup.restore(path)
    assert Repo.aggregate(Item, :count) == 0
    refute File.exists?(output)
    File.write!(cover, "Cover")
    File.write!(Path.join([path, "published-books", book.external_id <> ".epub"]), "broken")
    assert {:error, :checksum_mismatch} = Backup.restore(path)
    refute File.exists?(output)
  end

  test "new covers must match their extraction checksum before export", %{path: path} do
    book = original("published_book", "EPUB bytes")

    attrs =
      Map.put(
        book.attributes,
        "cover_sha256",
        :crypto.hash(:sha256, "Cover") |> Base.encode16(case: :lower)
      )

    Repo.query!("UPDATE items SET attributes=$1 WHERE id=$2", [attrs, book.id])
    file = Path.join([DataDir.root(), "published-books", book.external_id <> ".jpg"])
    File.write!(file, "altered")
    assert {:error, :checksum_mismatch} = Backup.create(path)
    refute File.exists?(path)
    File.write!(file, "Cover")
    assert {:ok, counts} = Backup.create(path)
    assert {:ok, ^counts} = Backup.verify(path)
  end

  test "refuses symlinks, missing bytes and damaged table data", %{path: path, output: output} do
    doc = original("document", "Original")
    source = Path.join([DataDir.root(), "documents", doc.external_id])
    File.rm!(source)
    assert {:error, :invalid_file} = Backup.create(path)
    refute File.exists?(path)
    File.write!(source, "Original")
    assert {:ok, _} = Backup.create(path)
    empty_target(output)
    archived = Path.join([path, "documents", doc.external_id])
    File.rm!(archived)
    File.ln_s!(source, archived)
    assert {:error, :invalid_file} = Backup.restore(path)
    refute File.exists?(output)
    File.rm!(archived)
    File.cp!(source, archived)
    table = Path.join(path, "items.jsonl")
    File.write!(table, String.replace(File.read!(table), "fixture-title", "changed"))
    assert {:error, :checksum_mismatch} = Backup.restore(path)
    assert Repo.aggregate(Item, :count) == 0
    refute File.exists?(output)
  end

  test "does not restore a snapshot from a different migration set", %{path: path, output: output} do
    assert {:ok, _} = Backup.create(path)
    manifest_path = Path.join(path, "manifest.json")
    manifest = manifest_path |> File.read!() |> Jason.decode!()
    File.write!(manifest_path, Jason.encode!(Map.put(manifest, "schema", [])))
    empty_target(output)
    assert {:error, :schema_mismatch} = Backup.restore(path)
    refute File.exists?(output)
  end

  test "restores the raw response, provenance and offline replay without any queued HTTP", %{
    path: path,
    output: output
  } do
    HTTP.Test.verify_on_exit!()
    source = source_fixture(kind: "rss", config: %{"url" => "https://news.example.org/feed"})

    feed =
      "<rss><channel><item><title>Archived item</title><link>https://news.example.org/item</link></item></channel></rss>"

    HTTP.Test.expect(Singularity.Knowledge.WebContent, fn _ -> HTTP.Test.text(feed) end)
    assert {:ok, run} = Singularity.Collection.run(source)
    assert {:ok, counts} = Backup.create(path)
    assert {:ok, ^counts} = Backup.verify(path)
    empty_target(output)
    assert {:ok, ^counts} = Backup.restore(path)
    assert [[^feed]] = Repo.query!("SELECT body FROM collection_bodies").rows
    assert [[1]] = Repo.query!("SELECT count(*) FROM collection_members").rows
    assert {:ok, _} = Singularity.Collection.replay(source.id, run.id)
    assert {:ok, %{mode: "replay", item_count: 1}} = Singularity.Collection.run(source)
    assert [[1]] = Repo.query!("SELECT count(*) FROM collection_bodies").rows
    assert [[2]] = Repo.query!("SELECT count(*) FROM collection_members").rows
    assert Repo.aggregate(Styx.Job, :count) == 1
  end

  test "software subscriptions round-trip scope and access mode without credentials", %{
    path: path,
    output: output
  } do
    configs = %{
      "github_organization" => %{
        "organization" => "acme",
        "scope" => "issues",
        "access" => "authenticated"
      },
      "github_repository" => %{"repo" => "acme/site", "scope" => "all", "access" => "public"},
      "gitlab_group" => %{"group" => "acme/subgroup", "scope" => "metadata"},
      "gitlab_project" => %{"project" => "acme/docs", "scope" => "files"},
      "hex_package" => %{"package" => "plug"}
    }

    for {kind, config} <- configs, do: source_fixture(kind: kind, config: config, name: kind)
    {:ok, _} = Settings.put_github_token("test-only")
    assert {:ok, counts} = Backup.create(path)
    empty_target(output)
    assert {:ok, ^counts} = Backup.restore(path)
    assert Map.new(Singularity.Sources.list_sources(), &{&1.kind, &1.config}) == configs
    assert Settings.get("github_token") == nil
  end

  test "does not export a token in a software subscription", %{path: path} do
    source_fixture(
      kind: "github_repository",
      config: %{"repo" => "org/test", "token" => "secret"}
    )

    assert {:error, :unsupported_source_config} = Backup.create(path)
    refute File.exists?(path)
  end

  test "does not export a credential-bearing feed URL", %{path: path} do
    source_fixture(kind: "rss", config: %{"url" => "https://site.example/feed?token=example"})
    assert {:error, :credential_in_url} = Backup.create(path)
    refute File.exists?(path)
  end

  test "verification checks table and asset hashes without restoring or exposing paths", %{
    path: path
  } do
    doc = original("document", "streamed")
    assert {:ok, counts} = Backup.create(path)
    assert {:ok, ^counts} = Backup.verify(path)
    File.write!(Path.join([path, "documents", doc.external_id]), "bad")
    assert {:error, :checksum_mismatch} = Backup.verify(path)
    File.write!(Path.join([path, "documents", doc.external_id]), "streamed")
    File.write!(Path.join(path, "items.jsonl"), "changed")
    assert {:error, :checksum_mismatch} = Backup.verify(path)
    events = Singularity.System.status().backups

    assert [
             %{success: false},
             %{success: false},
             %{operation: "verify", success: true},
             %{operation: "create", success: true}
           ] = events

    refute inspect(events) =~ path
    assert Repo.get!(Item, doc.id).title == "fixture-title"
  end

  test "restore refuses a target containing only managed credentials or access records", %{
    path: path,
    output: output
  } do
    assert {:ok, _} = Backup.create(path)
    empty_target(output)

    Repo.query!(
      "INSERT INTO agent_tokens(name,digest,inserted_at,updated_at) VALUES ('test',$1,now(),now())",
      [:crypto.strong_rand_bytes(32)]
    )

    assert {:error, :database_not_empty} = Backup.restore(path)
    assert [[1]] = Repo.query!("SELECT count(*) FROM agent_tokens").rows
    empty_target(output)

    Repo.query!(
      "INSERT INTO agent_access_events(operation,decision,inserted_at) VALUES ('read','deny',now())"
    )

    assert {:error, :database_not_empty} = Backup.restore(path)
    refute File.exists?(output)
  end

  defp original(kind, bytes) do
    digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    attrs =
      if kind == "document" do
        File.write!(Path.join(DataDir.path!("documents"), digest), bytes)
        %{"extraction_status" => "pending", "filename" => "example.md"}
      else
        dir = DataDir.path!("published-books")
        File.write!(Path.join(dir, digest <> ".epub"), bytes)
        File.write!(Path.join(dir, digest <> ".jpg"), "Cover")
        %{"metadata_status" => "pending", "filename" => "example.epub", "cover" => "jpg"}
      end

    project_fixture(
      kind: kind,
      external_id: digest,
      url: "urn:sha256:" <> digest,
      title: "fixture-title",
      attributes: attrs,
      content: "line one\n正文"
    )
  end

  defp set_data(path), do: Application.put_env(:singularity, :data_dir, path)

  defp empty_target(path) do
    Repo.query!("ROLLBACK TO SAVEPOINT before_fixture", [], sandbox_subtransaction: false)
    set_data(path)
  end
end
