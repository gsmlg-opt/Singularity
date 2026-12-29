defmodule SingularityWeb.EmbeddingProfilesLiveTest do
  use SingularityWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Singularity.Fixtures
  alias Singularity.Knowledge
  alias Singularity.Knowledge.{Embeddings, EmbeddingProfiles}

  setup do
    HTTP.Test.verify_on_exit!()

    for key <- [Embeddings, EmbeddingProfiles] do
      old = Application.fetch_env(:singularity, key)
      Application.delete_env(:singularity, key)

      on_exit(fn ->
        case old do
          {:ok, v} -> Application.put_env(:singularity, key, v)
          :error -> Application.delete_env(:singularity, key)
        end
      end)
    end

    :ok
  end

  test "adding a model requires a provider configured by the operator", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/system/embeddings")
    assert has_element?(view, "#embedding-disabled", "EMBEDDING_PROVIDERS")
    refute has_element?(view, "#configure-embedding")
    refute has_element?(view, "#embedding-models")
  end

  test "save, probe, activate, reindex, pause and remove a model without exposing credentials", %{
    conn: conn
  } do
    project_fixture()

    Application.put_env(:singularity, EmbeddingProfiles,
      providers: %{"local" => "https://vectors.example.org/v1/embeddings"},
      adapter: {HTTP.Test, __MODULE__}
    )

    {:ok, view, html} = live(conn, ~p"/system/embeddings")
    refute html =~ "vectors.example.org"
    assert has_element?(view, "dialog#embedding-modal #embedding-form")

    result =
      view
      |> form("#embedding-form", profile: %{provider: "local", model: "tiny", dimensions: "2"})
      |> render_submit()

    {:ok, view, _} = follow_redirect(result, conn, ~p"/system/embeddings")
    assert has_element?(view, "#embedding-active", "Local text only")
    [%{id: id}] = Knowledge.embedding_status().profiles
    assert has_element?(view, "#embedding-models", "tiny")

    HTTP.Test.expect(__MODULE__, fn _ ->
      HTTP.Test.json(%{data: [%{index: 0, embedding: [1, 0]}]})
    end)

    view |> element("#probe-#{id}") |> render_click()
    assert render_async(view, 5_000) =~ "Connection and vector dimensions verified."
    assert has_element?(view, "#activate-#{id}[data-confirm]")
    view |> element("#activate-#{id}") |> render_click()
    assert has_element?(view, "#embedding-active", "tiny")
    assert has_element?(view, "#embedding-progress", "0 / 1")
    assert has_element?(view, "#embedding-rebuild[data-confirm]")
    view |> element("#embedding-rebuild") |> render_click()
    assert render(view) =~ "Indexing scheduled."
    view |> element("#embedding-pause") |> render_click()
    assert has_element?(view, "#embedding-active", "Local text only")
    view |> element("#remove-#{id}") |> render_click()
    refute has_element?(view, "#embedding-models")
  end
end
