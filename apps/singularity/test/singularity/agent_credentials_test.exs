defmodule Singularity.AgentCredentialsTest do
  use Singularity.DataCase, async: false
  alias Singularity.Settings
  alias Singularity.Settings.Agents.{Event, Token}

  setup do
    old = Application.fetch_env(:singularity, :agent_management)
    Application.put_env(:singularity, :agent_management, true)

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:singularity, :agent_management, value)
        :error -> Application.delete_env(:singularity, :agent_management)
      end
    end)
  end

  test "rotation and revocation require the current token generation" do
    assert {:ok, first} = Settings.issue_agent_token("  单机 Agent ")
    assert String.starts_with?(first, "sgt_")
    assert [%{id: id, generation: 1, name: "单机 Agent"} = info] = Settings.agent_overview().tokens
    refute Map.has_key?(info, :digest)
    assert Repo.get!(Token, id).digest == :crypto.hash(:sha256, first)
    assert :managed == Settings.authorize_agent(:mcp, first)
    assert {:ok, second} = Settings.rotate_agent_token(id, 1)
    refute first == second
    assert {:error, :stale} = Settings.rotate_agent_token(id, 1)
    assert {:error, :stale} = Settings.revoke_agent_token(id, 1)
    assert :unauthorized == Settings.authorize_agent(:read, first)
    assert :managed == Settings.authorize_agent(:read, second)
    assert {:ok, :revoked} = Settings.revoke_agent_token(id, 2)
    assert :unauthorized == Settings.authorize_agent(:search, second)
    assert Settings.agent_overview().tokens == []
    assert Repo.get(Token, id) == nil
    events = Settings.agent_overview().events

    assert Enum.map(events, & &1.decision) ==
             ~w(unauthorized revoked managed unauthorized rotated managed issued)

    assert %{token_id: ^id, generation: 2} = Enum.at(events, 1)

    for private <- [first, second, "单机 Agent"] do
      refute inspect(events) =~ private
    end
  end

  test "disabled management fails closed on access, issue, rotation and revocation" do
    assert {:ok, secret} = Settings.issue_agent_token("client")
    [%{id: id}] = Settings.agent_overview().tokens
    Application.delete_env(:singularity, :agent_management)
    refute Settings.agent_management?()
    assert :unauthorized == Settings.authorize_agent(:read, secret)
    assert {:error, :disabled} = Settings.issue_agent_token("new")
    assert {:error, :disabled} = Settings.rotate_agent_token(id, 1)
    assert {:error, :disabled} = Settings.revoke_agent_token(id, 1)
  end

  test "malformed input and duplicate names cannot replace existing credentials" do
    for value <- [
          "",
          "    ",
          String.duplicate("a", 65),
          nil,
          [],
          "a\nb",
          <<"a", 0, "b">>,
          <<255>>
        ] do
      assert {:error, :invalid_name} = Settings.issue_agent_token(value)
    end

    assert {:ok, _} = Settings.issue_agent_token("client")
    assert {:error, :duplicate_name} = Settings.issue_agent_token("  client")

    for value <- [nil, -1, [], 0, 1.0, "1", 9_223_372_036_854_775_808] do
      assert {:error, :stale} = Settings.rotate_agent_token(value, 1)
      assert {:error, :stale} = Settings.revoke_agent_token(1, value)
    end

    assert [%{decision: "issued"}] = Settings.agent_overview().events
  end

  test "access slots wrap without retaining extra rows or logging client data" do
    Repo.query!("""
    INSERT INTO agent_access_events (operation, decision, inserted_at)
    SELECT 'mcp', 'origin', now() FROM generate_series(1, 1000)
    """)

    assert :unauthorized == Settings.authorize_agent(:search, "unrecognized-secret")
    assert Repo.aggregate(Event, :count) == 1000

    assert [%{operation: "search", decision: "unauthorized"} | _] =
             events = Settings.agent_overview().events

    assert length(events) == 50

    assert [[payload]] =
             Repo.query!(
               "SELECT row_to_json(e)::text FROM agent_access_events e ORDER BY id DESC LIMIT 1"
             ).rows

    refute payload =~ "unrecognized-secret"
  end

  @tag :tmp_dir
  test "logical backup excludes credentials and access history", %{tmp_dir: tmp} do
    assert {:ok, secret} = Settings.issue_agent_token("test-private-name")
    assert :managed == Settings.authorize_agent(:read, secret)
    path = Path.join(tmp, "snapshot")
    assert {:ok, _} = Singularity.Backup.create(path)
    assert File.exists?(Path.join(path, "items.jsonl"))
    refute File.exists?(Path.join(path, "agent_tokens.jsonl"))
    refute File.exists?(Path.join(path, "agent_access_events.jsonl"))
    refute File.read!(Path.join(path, "manifest.json")) =~ "agent_tokens"
  end
end
