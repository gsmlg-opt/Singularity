defmodule Singularity.HistoryTest do
  use Singularity.DataCase, async: true
  import Singularity.Fixtures
  alias Singularity.Knowledge
  alias Singularity.Knowledge.Item

  test "directed links are unique, visible from both ends and retain their endpoints" do
    a = project_fixture(removal_due_at: now())
    b = rfc_fixture(9110, removal_due_at: now())
    c = project_fixture()
    assert {:error, :invalid_link} = Knowledge.link_items(a.id, a.id)
    assert {:error, :not_found} = Knowledge.link_items(a.id, 9_000_000_000)
    assert Knowledge.list_item_sources(a.id) == []
    assert {:ok, link} = Knowledge.link_items(a.id, b.id)
    assert {:ok, _} = Knowledge.link_items(a.id, b.id)
    assert [%{outgoing: true, item: %{id: id}}] = Knowledge.history!(a.id, 1).links
    assert id == b.id
    assert [%{outgoing: false, item: %{id: id}}] = Knowledge.history!(b.id, 1).links
    assert id == a.id
    assert {:error, :not_found} = Knowledge.unlink_item(c.id, link.id)
    assert :ok = Knowledge.unlink_item(b.id, link.id)
    assert Knowledge.history!(a.id, 1).links == []

    for x <- [a, b] do
      assert [%{source_id: nil, removed_at: nil}] = Knowledge.list_item_sources(x.id)
      assert is_nil(Repo.reload!(x).removal_due_at)
    end
  end

  test "raw writes archive text but operational refreshes do not copy it" do
    a = project_fixture(content: "before", attributes: %{"author" => "Person", "rank" => 2})
    row = from i in Item, where: i.id == ^a.id

    Repo.update_all(row,
      set: [details_error: "temporary", attributes: %{"author" => "Person", "rank" => 1}]
    )

    assert %{versions: [], item: %{revision: 1}} = Knowledge.history!(a.id, 1)
    Repo.update_all(row, set: [content: "after", attributes: %{"rank" => 1}])
    assert %{versions: [%{revision: 1}], item: %{revision: 2}} = Knowledge.history!(a.id, 1)
    assert {:error, :stale} = Knowledge.restore_version(a.id, 1, 1)
    assert {:error, :not_found} = Knowledge.restore_version(a.id, 99, 2)
    assert {:ok, restored} = Knowledge.restore_version(a.id, 1, 2)
    assert restored.revision == 3
    assert restored.content == "before"
    assert restored.attributes == %{"author" => "Person", "rank" => 1}
    assert Knowledge.item_version(a.id, 2).content == "after"
    assert {:error, :unchanged} = Knowledge.restore_version(a.id, 1, 3)
    assert [%{source_id: nil}] = Knowledge.list_item_sources(a.id)
    assert {[_], false} = Knowledge.search_items("before", 1, 10, :lexical)
    assert {[], false} = Knowledge.search_items("after", 1, 10, :lexical)
  end

  test "project citations preserve web origins and omit private git remote details" do
    web = project_fixture(url: "http://git.example.org:8080/Group/Project")

    git =
      project_fixture(
        url: "ssh://private@git.example.org/Group/Client",
        external_id: "git.example.org/group/client"
      )

    assert {:ok, %{source: "http://git.example.org:8080/Group/Project"}} =
             Knowledge.agent_read(%{"id" => web.id})

    assert {:ok, %{source: "git.example.org/group/client"}} =
             Knowledge.agent_read(%{"id" => git.id})
  end

  test "pinned citations survive updates, unpinned citations detect drift" do
    a = project_fixture(instruction: "古文")
    assert {:ok, %{citation: %{revision: 1} = citation}} = Knowledge.agent_read(%{"id" => a.id})
    assert {:ok, %{revision: 2}} = Knowledge.update_instruction(a, %{"instruction" => "新版"})
    args = citation |> Jason.encode!() |> Jason.decode!()
    assert {:ok, %{text: "古文", revision: 1}} = Knowledge.agent_read(args)
    assert {:error, :citation_changed} = Knowledge.agent_read(Map.delete(args, "revision"))
    assert {:error, :not_found} = Knowledge.agent_read(%{args | "revision" => "3"})
    assert {:error, :invalid_arguments} = Knowledge.agent_read(%{args | "revision" => 0})
    assert {:ok, %{results: [%{revision: 2}]}} = Knowledge.agent_search(%{"q" => "新版"})
  end
end
