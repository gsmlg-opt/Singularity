defmodule Singularity.KnowledgeBookRepairTest do
  use Singularity.DataCase, async: false

  alias Singularity.{DataDir, Knowledge}

  @tag :tmp_dir
  test "reconciliation reports first and removes only old orphaned files on request", %{
    tmp_dir: tmp_dir
  } do
    previous = DataDir.root()
    on_exit(fn -> Application.put_env(:singularity, :data_dir, previous) end)
    Application.put_env(:singularity, :data_dir, tmp_dir)
    directory = DataDir.path!("published-books")
    name = String.duplicate("1", 64) <> ".epub"
    file = Path.join(directory, name)
    other = Path.join(directory, "another.epub")
    File.write!(file, "orphan")
    File.write!(other, "unrelated")
    assert %{orphans: [{^name, :unreferenced}]} = Knowledge.reconcile_book_files(cleanup: true)
    File.touch!(file, System.os_time(:second) - 90_000)
    assert %{orphans: [{^name, :unreferenced}]} = Knowledge.reconcile_book_files()
    assert File.regular?(file)
    assert %{orphans: [{^name, :removed}]} = Knowledge.reconcile_book_files(cleanup: true)
    refute File.exists?(file)
    assert File.regular?(other)
  end
end
