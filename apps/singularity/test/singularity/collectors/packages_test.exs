defmodule Singularity.Collectors.PackagesTest do
  use ExUnit.Case, async: false

  alias Singularity.Collectors.{
    CratesPackage,
    GoModule,
    HexPackage,
    NpmPackage,
    PubPackage,
    PypiPackage
  }

  alias Singularity.Collector.Page
  @now ~U[2026-12-29 00:00:00Z]
  @registries [
    {HexPackage, "plug", "hex.pm", "/api/packages/plug"},
    {NpmPackage, "@scope/app", "registry.npmjs.org", "/@scope%2Fapp"},
    {PypiPackage, "Data_.SET", "pypi.org", "/pypi/data-set/json"},
    {CratesPackage, "itoa", "crates.io", "/api/v1/crates/itoa"},
    {GoModule, "github.com/Acme/Mod", "proxy.golang.org", "/github.com/!acme/!mod/@latest"},
    {PubPackage, "path", "pub.dev", "/api/packages/path"}
  ]

  defp config(name), do: %{"package" => name}
  defp fixture(name), do: File.read!(Path.expand("../../fixtures/packages/" <> name, __DIR__))
  defp json(name), do: JSON.decode!(fixture(name <> ".json"))

  defp parse(module, name, data, cursor \\ %{}) do
    body = if is_binary(data), do: data, else: JSON.encode!(data)
    module.parse_page(config(name), @now, cursor, body)
  end

  test "names are normalized only where registry identity permits it" do
    assert {:ok, %{"package" => "data-set"}} = PypiPackage.validate_config(config(" Data___set "))

    assert {:ok, %{"package" => "github.com/Acme/Mod"}} =
             GoModule.validate_config(config("github.com/Acme/Mod"))

    assert {:ok, %{"package" => "@scope/app"}} = NpmPackage.validate_config(config("@scope/app"))

    assert {:ok, %{"package" => "JSONStream"}} = NpmPackage.validate_config(config("JSONStream"))

    for {mod, _, _, _} <- @registries,
        bad <- [
          nil,
          [],
          12,
          "",
          "/",
          "..",
          "evil.test/../bad",
          "name?query",
          "https://other.test/path",
          "@scope/x/y",
          "%2E%2E",
          "target#secret",
          String.duplicate("a", 513)
        ] do
      assert {:error, [package: _]} = mod.validate_config(config(bad))
      assert {:error, :invalid_package_request} = mod.fetch_page(config(bad), @now, %{}, %{})
    end
  end

  test "all public endpoints use the shared conditional transport and a fixed host" do
    HTTP.Test.verify_on_exit!()

    for {mod, name, host, path} <- @registries do
      old = Application.fetch_env(:singularity, mod)
      Application.put_env(:singularity, mod, adapter: {HTTP.Test, mod})

      on_exit(fn ->
        case old do
          {:ok, value} -> Application.put_env(:singularity, mod, value)
          :error -> Application.delete_env(:singularity, mod)
        end
      end)

      HTTP.Test.expect(mod, fn request ->
        assert request.url.host == host
        assert request.url.path == path
        assert request.transport_options[:redirect] == :manual
        refute HTTP.Headers.get(request.headers, "authorization")
        assert HTTP.Headers.get(request.headers, "user-agent") =~ "gsmlg-opt/Singularity"
        assert HTTP.Headers.get(request.headers, "if-none-match") == "old"
        HTTP.Test.response(200, "fixture", [{"etag", "fresh"}])
      end)

      assert {:ok, %Page{body: "fixture", validators: %{"etag" => "fresh"}}} =
               mod.fetch_page(config(name), @now, %{}, %{"etag" => "old"})
    end
  end

  test "a missing, empty or unrelated representation cannot replace a package" do
    for {mod, name, _, _} <- @registries, data <- ["", "[]", "{}", "null", "not json", <<255>>] do
      assert {:error, :invalid_package_response} = parse(mod, name, data)
    end

    assert {:error, _} = parse(HexPackage, "ecto", json("hex"))
    assert {:error, _} = parse(PubPackage, "http", json("pub"))
    assert {:error, _} = parse(PypiPackage, "unrelated", json("pypi"))
    assert {:error, _} = parse(CratesPackage, "serde", json("crates"))
    assert {:error, _} = parse(NpmPackage, "caps", json("npm"))
    assert {:error, _} = parse(GoModule, "rsc.io/quote", %{"Version" => "v1.2.3/../../danger"})
  end

  test "Hex only yields a package after reading the selected release" do
    pkg = Map.update!(json("hex"), "releases", &[nil | &1])
    assert {:ok, %{entries: [], skipped: 1}, cursor} = parse(HexPackage, "plug", pkg)
    assert cursor["version"] == "1.21.0"

    assert {:error, _} =
             parse(HexPackage, "plug", %{"version" => "1.18.0", "requirements" => %{}}, cursor)

    assert {:error, _} =
             HexPackage.fetch_page(
               config("plug"),
               @now,
               %{cursor | "version" => "1/../../other"},
               %{}
             )

    assert {:error, _} = HexPackage.fetch_page(config("ecto"), @now, cursor, %{})
    requirements = %{"mime" => %{"requirement" => "~> 2.0"}, "invalid" => nil}
    release = %{"version" => "1.21.0", "requirements" => requirements}

    assert {:ok, %{entries: [entry], skipped: 1}, nil} =
             parse(HexPackage, "plug", release, cursor)

    assert entry.external_id == "hex:plug"
    assert entry.item_kind == "software_package"
    assert entry.item_attributes["dependencies"] == %{"mime" => "~> 2.0"}
    assert entry.item_attributes["repository"] == "https://github.com/elixir-plug/plug"
    assert entry.item_attributes["docs"] == "https://hexdocs.pm/plug/1.21.0/"
    assert entry.published_at == ~U[2026-12-22 10:02:59Z]
    assert entry.content =~ "mime ~> 2.0"
  end

  test "npm selects dist-tags.latest, retains scoped names and strips non-web links" do
    assert {:ok, %{entries: [entry]}, nil} = parse(NpmPackage, "tiny-tarball", json("npm"))
    assert entry.item_attributes["version"] == "1.0.0"

    package = %{
      "name" => "@org/lib",
      "dist-tags" => %{"latest" => "1.0.1"},
      "homepage" => "https://user:secret@bad.example.com",
      "repository" => %{"url" => "git+https://github.com/org/lib.git"},
      "versions" => %{
        "1.2.0-beta" => %{"version" => "1.2.0-beta"},
        "bad" => "invalid",
        "1.0.1" => %{
          "version" => "1.0.1",
          "dependencies" => %{"@types/node" => "^20"},
          "peerDependencies" => %{"react" => ">=18"}
        }
      }
    }

    assert {:ok, %{entries: [pkg], skipped: 1}, nil} = parse(NpmPackage, "@org/lib", package)
    assert pkg.external_id == "npm:@org/lib"
    refute Map.has_key?(pkg.item_attributes, "homepage")
    assert pkg.item_attributes["repository"] == "https://github.com/org/lib.git"
    assert pkg.item_attributes["versions"] == ["1.0.1", "1.2.0-beta"]

    assert pkg.item_attributes["dependencies"] == %{
             "@types/node" => "^20",
             "react" => ">=18 (peer)"
           }

    assert {:error, _} =
             parse(NpmPackage, "@org/lib", put_in(package, ["dist-tags", "latest"], "next"))
  end

  test "PyPI preserves markers and tolerates the removal of the old releases field" do
    data =
      json("pypi") |> Map.delete("releases") |> update_in(["info", "requires_dist"], &[42 | &1])

    assert {:ok, %{entries: [entry], skipped: 1}, nil} = parse(PypiPackage, "SampleProject", data)
    assert entry.external_id == "pypi:sampleproject"
    assert entry.item_attributes["versions"] == ["4.0.0"]
    assert entry.item_attributes["dependencies"]["peppercorn"] == "*"
    assert entry.item_attributes["dependencies"]["coverage"] == "; extra == 'test'"
  end

  test "crates.io adds selected version metadata and target-specific dependencies" do
    assert {:ok, %{entries: []}, next} = parse(CratesPackage, "itoa", json("crates"))

    data = %{
      "dependencies" => [
        nil,
        %{"crate_id" => "serde", "req" => "^1", "kind" => "build", "optional" => true}
      ]
    }

    assert {:ok, %{entries: [entry], skipped: 1}, nil} = parse(CratesPackage, "itoa", data, next)
    assert entry.external_id == "crates:itoa"
    assert entry.item_attributes["version"] == "1.0.19"
    assert entry.item_attributes["license"] == "MIT OR Apache-2.0"
    assert entry.item_attributes["dependencies"]["serde"] == "^1 (build, optional)"
  end

  test "Go reads proxy versions, quoted paths and require blocks, never follows replace" do
    name = "rsc.io/quote"
    assert {:ok, _, list} = parse(GoModule, name, %{"Version" => "v1.5.2"})

    assert {:ok, %{skipped: 1}, manifest} =
             parse(GoModule, name, "v1.1.0\nbroken\nv1.5.2\nv1.2.0\n", list)

    assert {:error, _} = parse(GoModule, name, "module other.dev/thing", manifest)
    assert {:ok, %{entries: [entry]}, nil} = parse(GoModule, name, fixture("quote.mod"), manifest)
    assert entry.item_attributes["versions"] == ~w(v1.5.2 v1.2.0 v1.1.0)
    assert entry.item_attributes["dependencies"] == %{"rsc.io/sampler" => "v1.3.0"}
    assert {:ok, _, pseudo} = parse(GoModule, name, "", list)

    text = """
    module rsc.io/quote
    require (
      github.com/Acme/one v1.0.2 // indirect
      invalid
    )
    replace github.com/Acme/one => ../private
    """

    assert {:ok, %{entries: [module], skipped: 1}, nil} = parse(GoModule, name, text, pseudo)
    assert module.item_attributes["dependencies"] == %{"github.com/Acme/one" => "v1.0.2"}
  end

  test "pub.dev accepts leading underscores in package and dependency names" do
    name = "_fe_analyzer_shared"
    assert {:ok, %{"package" => ^name}} = PubPackage.validate_config(config(name))
    doc = put_in(json("pub"), ["latest", "pubspec", "dependencies"], %{name => "^90.0.0"})
    assert {:ok, %{entries: [entry], skipped: 0}, nil} = parse(PubPackage, "path", doc)
    assert entry.item_attributes["dependencies"][name] == "^90.0.0"
  end

  test "pub.dev retains pubspec runtime and Flutter SDK requirements and counts invalid rows" do
    doc =
      json("pub")
      |> put_in(["latest", "pubspec", "dependencies"], %{
        "flutter" => %{"sdk" => "flutter"},
        "meta" => "^1"
      })
      |> update_in(["versions"], &[nil | &1])

    assert {:ok, %{entries: [entry], skipped: 1}, nil} = parse(PubPackage, "path", doc)
    assert entry.external_id == "pub:path"
    assert entry.item_attributes["dependencies"] == %{"flutter" => "sdk flutter", "meta" => "^1"}
    assert entry.item_attributes["docs"] == "https://pub.dev/documentation/path/1.9.1/"
  end

  test "bounded metadata keeps large histories out of checkpoints and UI payloads" do
    versions = for n <- 1..600, do: %{"version" => "1.0.#{n}"}

    pkg =
      json("hex")
      |> Map.put("releases", [%{"version" => "1.21.0"} | versions])
      |> put_in(["meta", "description"], String.duplicate("例", 2000))

    assert {:ok, _, cursor} = parse(HexPackage, "plug", pkg)
    assert JSON.decode!(JSON.encode!(cursor)) == cursor
    assert byte_size(JSON.encode!(cursor)) < 8192
    requirements = for n <- 1..250, into: %{}, do: {"pkg-#{n}", %{"requirement" => "~> 1"}}
    release = %{"version" => "1.21.0", "requirements" => requirements}
    assert {:ok, %{entries: [entry]}, nil} = parse(HexPackage, "plug", release, cursor)
    attrs = entry.item_attributes
    assert attrs["versions_truncated"] and attrs["versions_total"] == 601
    assert length(attrs["versions"]) == 128
    assert attrs["dependencies_truncated"] and attrs["dependencies_total"] == 250
    assert map_size(attrs["dependencies"]) == 200
  end
end
