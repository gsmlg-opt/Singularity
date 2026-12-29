defmodule Singularity.Collectors.PackageSyncTest do
  use Singularity.DataCase, async: false

  alias Singularity.{Collection, Sources}
  alias Singularity.Collectors.HexPackage
  alias Singularity.Knowledge.Item

  setup do
    HTTP.Test.verify_on_exit!()
    old = Application.fetch_env(:singularity, HexPackage)
    Application.put_env(:singularity, HexPackage, adapter: {HTTP.Test, HexPackage})

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:singularity, HexPackage, value)
        :error -> Application.delete_env(:singularity, HexPackage)
      end
    end)
  end

  test "a failed release request resumes after metadata, then revalidates and replays offline" do
    assert {:ok, source} =
             Sources.create_source(%{
               "name" => "Plug releases",
               "kind" => "hex_package",
               "config" => %{"package" => "plug"}
             })

    pkg = File.read!(Path.expand("../../fixtures/packages/hex.json", __DIR__))
    version = JSON.decode!(pkg)["latest_stable_version"]
    root = "/api/packages/plug"
    details = root <> "/releases/" <> version

    HTTP.Test.expect(HexPackage, fn request ->
      assert request.url.path == root
      HTTP.Test.response(200, pkg, [{"etag", "manifest"}])
    end)

    assert {:more, %{id: run_id, item_count: 0}} = Collection.run(source)

    HTTP.Test.expect(HexPackage, fn request ->
      assert request.url.path == details
      HTTP.Test.response(503, "", [{"retry-after", "15"}])
    end)

    assert {:error, {:rate_limited, 15}, %{id: ^run_id}} = Collection.run(source)
    refute Repo.get_by(Item, external_id: "hex:plug")

    HTTP.Test.expect(HexPackage, fn request ->
      assert request.url.path == details
      data = %{version: version, requirements: %{"mime" => %{requirement: "~> 2.0"}}}
      HTTP.Test.response(200, JSON.encode!(data), [{"etag", "release"}])
    end)

    assert {:ok, %{id: ^run_id, added_count: 1, item_count: 1, page_count: 2}} =
             Collection.run(source)

    item = Repo.get_by!(Item, kind: "software_package", external_id: "hex:plug")
    assert item.revision == 1
    assert item.content =~ "mime ~> 2.0"
    assert item.attributes["version"] == version

    HTTP.Test.expect(HexPackage, 2, fn request ->
      assert HTTP.Headers.get(request.headers, "if-none-match") ==
               Map.fetch!(%{root => "manifest", details => "release"}, request.url.path)

      HTTP.Test.response(304, "")
    end)

    assert {:more, _} = Collection.run(source)
    assert {:ok, %{id: second_id, unchanged_count: 2, updated_count: 0}} = Collection.run(source)
    assert {:ok, _} = Collection.replay(source.id, second_id)
    assert {:more, _} = Collection.run(source)
    assert {:ok, %{mode: "replay", item_count: 1}} = Collection.run(source)
    assert Repo.get!(Item, item.id).revision == item.revision
    assert Repo.aggregate(Item, :count) == 1

    HTTP.Test.expect(HexPackage, fn _ -> HTTP.Test.response(304, "") end)

    HTTP.Test.expect(HexPackage, fn _ ->
      HTTP.Test.json(%{version: version, requirements: %{"mime" => %{requirement: "~> 3.0"}}})
    end)

    assert {:more, _} = Collection.run(source)
    assert {:ok, %{updated_count: 1}} = Collection.run(source)
    updated = Repo.reload!(item)
    assert updated.revision == 2
    assert updated.content =~ "mime ~> 3.0"
    assert updated.attributes["dependencies"]["mime"] == "~> 3.0"
  end
end
