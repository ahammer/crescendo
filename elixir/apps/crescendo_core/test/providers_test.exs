defmodule CrescendoCore.Runtime.ProvidersTest do
  use ExUnit.Case, async: true

  alias CrescendoCore.Runtime.Providers.{Agy, Claude, Codex}

  setup do
    tmp = Path.join(System.tmp_dir!(), "crescendo_core_prov_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, tmp: tmp}
  end

  defp write_fake_cli(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/usr/bin/env bash\nset -euo pipefail\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end

  test "Agy parses models, probes dual-pool quota, and streams structured turn", %{tmp: tmp} do
    fake_agy =
      write_fake_cli(tmp, "fake-agy", """
      if [ "${1:-}" = "usage" ]; then
        echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.88}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-5h","window":"5h","remaining_fraction":0.95}]}]}}}'
        exit 0
      fi
      if [ "${1:-}" = "models" ]; then
        echo "gemini-4-neon-high             Gemini 4 Neon (High)"
        echo "claude-opus-5-5-high           Claude Opus 5.5 (High)"
        exit 0
      fi
      echo '{"type":"thinking","text":"analyzing"}'
      echo '{"conversation_id":"conv-42","model":"gemini-4-neon-high","response":"{\\"complexity\\":\\"complex\\",\\"risk\\":\\"high\\"}","usage":{"input_tokens":100,"output_tokens":40,"total_tokens":140}}'
      """)

    assert {:ok, models} = Agy.list_models(command: fake_agy)
    assert Enum.any?(models, &(&1.slug == "gemini-4-neon-high" and &1.pool_id == "agy:gemini"))
    assert Enum.any?(models, &(&1.slug == "claude-opus-5-5-high" and &1.pool_id == "agy:3p"))

    assert {:ok, pools} = Agy.probe_quota(command: fake_agy)
    assert Enum.map(pools, & &1.pool_id) |> Enum.sort() == ["agy:3p", "agy:gemini"]

    assert {:ok, session} = Agy.start_session(tmp, command: fake_agy, model: "gemini-4-neon-high", mode: :read_only)
    parent = self()

    assert {:ok, result, updated} =
             Agy.run_turn(session, "classify", on_event: fn ev -> send(parent, {:ev, ev.kind}) end)

    assert result.status == :ok
    assert result.structured_output == %{"complexity" => "complex", "risk" => "high"}
    assert result.usage.total_tokens == 140
    assert updated.conversation_id == "conv-42"
    assert_received {:ev, :turn_started}
    assert_received {:ev, :delta}
    assert_received {:ev, :turn_completed}
  end

  test "Agy passes --settings and omits --effort for Orchestrator models", %{tmp: tmp} do
    args_file = Path.join(tmp, "agy_args.txt")

    fake_agy =
      write_fake_cli(tmp, "fake-agy-orch", """
      if [ "${1:-}" = "models" ]; then
        echo "gemini-pro-orchestrator-neon   Orchestrator (Neon)"
        echo "gemini-helium-high             Gemini Helium (High)"
        exit 0
      fi
      printf '%s\\n' "$@" > "#{args_file}"
      echo '{"event":"init","conversation_id":"conv-orch-1","init":{"model":"gemini-pro-orchestrator-neon"}}'
      echo '{"event":"result","result":{"conversation_id":"conv-orch-1","status":"SUCCESS","response":"done","usage":{"input_tokens":500,"output_tokens":100,"total_tokens":600}}}'
      """)

    assert {:ok, models} = Agy.list_models(command: fake_agy)
    assert Enum.any?(models, &(&1.slug == "gemini-pro-orchestrator-neon" and &1.pool_id == "agy:gemini" and &1.family == :gemini))
    assert Enum.any?(models, &(&1.slug == "gemini-helium-high" and &1.pool_id == "agy:gemini" and &1.family == :gemini))

    settings = %{"orchestrator" => %{"planner" => "gemini-4-neon-xhigh", "executor" => "gemini-helium-high"}}

    assert {:ok, session} =
             Agy.start_session(tmp,
               command: fake_agy,
               model: "gemini-pro-orchestrator-neon",
               effort: "high",
               settings_json: settings,
               mode: :auto
             )

    assert {:ok, result, _updated} = Agy.run_turn(session, "implement feature")
    assert result.status == :ok
    assert result.observed_model == "gemini-pro-orchestrator-neon"
    assert result.cost_usd_micro > 0

    argv = args_file |> File.read!() |> String.split("\n", trim: true)
    assert "--model" in argv
    assert "gemini-pro-orchestrator-neon" in argv
    refute "--effort" in argv

    settings_idx = Enum.find_index(argv, &(&1 == "--settings"))
    assert is_integer(settings_idx)
    assert Jason.decode!(Enum.at(argv, settings_idx + 1)) == settings
  end

  test "Claude streams assistant blocks, cost, permission modes, and rate-limit detection", %{tmp: tmp} do
    args_file = Path.join(tmp, "claude_args.txt")

    fake_claude =
      write_fake_cli(tmp, "fake-claude", """
      printf '%s\\n' "$@" > "#{args_file}"
      echo '{"type":"system","session_id":"cl-99","model":"claude-opus-5-6"}'
      echo '{"type":"assistant","session_id":"cl-99","message":{"content":[{"type":"text","text":"{\\"verdict\\":\\"approve\\"}"}]}}'
      echo '{"type":"result","session_id":"cl-99","is_error":false,"total_cost_usd":0.042,"usage":{"input_tokens":200,"output_tokens":50,"output_tokens_details":{"thinking_tokens":12}}}'
      """)

    assert {:ok, models} = Claude.list_models()
    assert Enum.any?(models, &(&1.slug == "claude-opus-5-6" and &1.pool_id == "claude" and &1.family == :claude))

    assert {:ok, session} = Claude.start_session(tmp, command: fake_claude, model: "claude-opus-5-6", effort: "high", mode: :read_only)
    assert {:ok, result, updated} = Claude.run_turn(session, "review PR")
    assert result.status == :ok
    assert result.observed_model == "claude-opus-5-6"
    assert result.structured_output == %{"verdict" => "approve"}
    assert result.cost_usd_micro == 42_000
    assert result.usage.thinking_tokens == 12
    assert updated.session_id == "cl-99"

    read_only_argv = args_file |> File.read!() |> String.split("\n", trim: true)
    assert "--permission-mode" in read_only_argv
    assert "plan" in read_only_argv
    refute "--dangerously-skip-permissions" in read_only_argv
    assert "--model" in read_only_argv
    assert "claude-opus-5-6" in read_only_argv
    assert "--effort" in read_only_argv
    assert "high" in read_only_argv

    assert {:ok, auto_session} =
             Claude.start_session(tmp, command: fake_claude, model: "claude-opus-5-6", effort: "xhigh", mode: :auto)

    assert {:ok, _auto_result, _} = Claude.run_turn(auto_session, "implement feature")
    auto_argv = args_file |> File.read!() |> String.split("\n", trim: true)
    assert "--dangerously-skip-permissions" in auto_argv
    refute "--permission-mode" in auto_argv

    fake_auth_fail =
      write_fake_cli(tmp, "fake-claude-auth-fail", """
      echo '{"type":"system","session_id":"cl-auth","model":"claude-opus-5-6"}'
      echo '{"type":"result","session_id":"cl-auth","is_error":true,"result":"Failed to authenticate: OAuth session expired and could not be refreshed"}'
      exit 1
      """)

    assert {:ok, auth_session} = Claude.start_session(tmp, command: fake_auth_fail, model: "claude-opus-5-6")
    assert {:ok, auth_result, _} = Claude.run_turn(auth_session, "test")
    assert auth_result.status == :rate_limited
  end

  test "Codex executes json turns and probes quota", %{tmp: tmp} do
    fake_codex =
      write_fake_cli(tmp, "fake-codex", """
      if [ "${1:-}" = "app-server" ]; then
        while IFS= read -r line; do
          if echo "$line" | grep -q '"id":2'; then
            echo '{"id":2,"result":{"rateLimits":{"planType":"plus","primary":{"usedPercent":12,"windowDurationMins":300}}}}'
            exit 0
          fi
        done
      fi
      echo '{"type":"thread.started","thread_id":"th-7"}'
      echo '{"type":"item.completed","item":{"type":"agent_message","text":"{\\"verdict\\":\\"approve\\"}"}}'
      echo '{"type":"turn.completed","usage":{"input_tokens":80,"output_tokens":20}}'
      """)

    assert {:ok, [quota]} = Codex.probe_quota(command: fake_codex)
    assert quota.pool_id == "codex"

    assert {:ok, session} = Codex.start_session(tmp, command: fake_codex, model: "gpt-6.2-sol", mode: :read_only)
    assert {:ok, result, updated} = Codex.run_turn(session, "review")
    assert result.status == :ok
    assert result.structured_output == %{"verdict" => "approve"}
    assert updated.thread_id == "th-7"
  end
end
