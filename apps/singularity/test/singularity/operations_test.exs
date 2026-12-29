defmodule Singularity.OperationsTest do
  use Singularity.DataCase, async: false
  import Singularity.Fixtures
  alias Singularity.{DataDir, Knowledge}
  alias Singularity.System, as: Operations

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    previous = DataDir.root()
    Application.put_env(:singularity, :data_dir, tmp)
    on_exit(fn -> Application.put_env(:singularity, :data_dir, previous) end)
    :ok
  end

  defp failed_job(item, state) do
    {:ok, job} = Knowledge.enqueue_details(item.id)
    Repo.update_all(from(j in Styx.Job, where: j.id == ^job.id), set: [state: state, attempt: 1])
    job.id
  end

  test "a retryable job advances in place without leaking arguments or being replayable" do
    id = failed_job(project_fixture(), "retryable")
    assert [%{id: ^id} = row] = Operations.status().failed_jobs
    refute Map.has_key?(row, :args)
    refute Map.has_key?(row, :errors)
    assert {:ok, ^id} = Operations.retry_job(to_string(id))
    assert {:error, :unavailable} = Operations.retry_job(id)
    assert Repo.get!(Styx.Job, id).state == "available"
    assert {:error, :unavailable} = Operations.retry_job("-4")
  end

  test "discarded jobs retain history and reinsert at most one active job" do
    item = project_fixture()
    id = failed_job(item, "discarded")
    assert {:ok, new_id} = Operations.retry_job(id)
    refute new_id == id
    assert Repo.get!(Styx.Job, id).meta["requeued_as"] == new_id
    assert {:error, :unavailable} = Operations.retry_job(id)
    assert Operations.status().failed_jobs == []
    other = project_fixture()
    old_id = failed_job(other, "discarded")
    {:ok, _job} = Knowledge.enqueue_details(other.id)
    assert {:error, :already_active} = Operations.retry_job(old_id)
    assert Repo.aggregate(from(j in Styx.Job, where: j.state == "available"), :count) == 2
  end

  test "storage, cover and integrity checks recognize missing, corrupt and older files" do
    book = digest("book data")
    doc = digest("doc")

    project_fixture(
      kind: "published_book",
      external_id: book,
      attributes: %{"cover" => "jpg", "cover_sha256" => digest("jpeg bytes")}
    )

    project_fixture(kind: "document", external_id: doc)
    books = DataDir.path!("published-books")
    File.write!(Path.join(books, book <> ".epub"), "book data")
    File.write!(Path.join(books, book <> ".jpg"), "corrupt")
    assert %{checked: 2, issue_count: 2, bytes: 16} = report = Operations.check_files()
    assert Enum.sort(Enum.map(report.issues, & &1.status)) == [:corrupt, :missing]
    older = digest("older")
    project_fixture(kind: "published_book", external_id: older, attributes: %{"cover" => "jpg"})
    File.write!(Path.join(books, older <> ".epub"), "older")
    File.write!(Path.join(books, older <> ".jpg"), <<255, 216, 255, 0>>)
    assert Operations.check_files().legacy_covers == 1
    assert %{items: 3, versions: 0, passages: 0} = Operations.status().storage
    Singularity.Knowledge.Chunks.refresh(3)
    assert Operations.status().storage.passages >= 3
  end

  test "quarantine rechecks the reference, rejects unsafe paths and never deletes bytes", %{
    tmp_dir: root
  } do
    target = DataDir.path!("documents")
    name = digest("lost")
    file = Path.join(target, name)
    key = "documents/" <> name
    File.write!(file, "lost")
    assert [%{status: :recent}] = Operations.check_files().issues
    assert {:error, _} = Operations.quarantine(key)
    assert {:error, :invalid} = Operations.quarantine("../" <> name)
    File.touch!(file, System.os_time(:second) - 90_000)
    assert [%{status: :orphan, key: ^key}] = Operations.check_files().issues
    restored = project_fixture(kind: "document", external_id: name)
    assert {:error, :unavailable} = Operations.quarantine(key)
    assert File.exists?(file)
    Repo.delete!(restored)
    assert {:ok, :quarantined} = Operations.quarantine(key)
    refute File.exists?(file)
    [moved] = Path.wildcard(Path.join([root, "quarantine", "*", name]))
    assert File.read!(moved) == "lost"
    File.ln_s!(moved, file)
    assert [%{status: :unsafe}] = Operations.check_files().issues
    assert {:error, _} = Operations.quarantine(key)
    assert File.read!(moved) == "lost"
  end

  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
