defmodule CrescendoWorker.ConfigAndProbeTest do
  use ExUnit.Case, async: true

  alias CrescendoWorker.{Config, Executor, HealthProbe}

  test "loads worker.yml and derives mTLS RPC and artifact URLs" do
    tmp = Path.join(System.tmp_dir!(), "crescendo_wcfg_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)

    yml = Path.join(tmp, "worker.yml")

    File.write!(yml, """
    node_id: mac-studio
    master_url: wss://192.168.1.10:4281/cluster/ws
    tls:
      cacertfile: ca.pem
      certfile: node.pem
      keyfile: node.key
    slots: 4
    priority: 60
    capabilities: [macos, xcode]
    locks: {gpu: 1}
    """)

    assert {:ok, cfg} = Config.load(yml)
    assert cfg.node_id == "mac-studio"
    assert cfg.rpc_url == "https://192.168.1.10:4281/cluster/rpc"
    assert cfg.artifact_base_url == "https://192.168.1.10:4281/cluster/artifacts"
    assert cfg.slots == 4
    assert "xcode" in cfg.capabilities
  end

  test "HealthProbe detects local OS/arch and Executor runs command tasks" do
    probe = HealthProbe.probe()
    assert probe["os"] in ["linux", "macos", "windows"]
    assert is_map(probe["providers"])

    tmp = Path.join(System.tmp_dir!(), "crescendo_wexec_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)

    parent = self()
    emit = fn type, payload -> send(parent, {:emitted, type, payload}) end

    assert {:ok, %{"status" => "ok", "text" => out}} =
             Executor.run_task(%{"kind" => "command", "lease_id" => "l1", "work_item" => "CR-1", "command" => "echo worker_ok"}, tmp, emit)

    assert String.trim(out) == "worker_ok"
    assert_received {:emitted, "task.ack", %{"lease_id" => "l1"}}
    assert_received {:emitted, "task.turn_result", %{"status" => "ok"}}
  end

  test "Executor forwards settings_json and omits --effort for AGY Orchestrator tasks" do
    tmp = Path.join(System.tmp_dir!(), "crescendo_wexec_agy_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)

    args_file = Path.join(tmp, "worker_agy_args.txt")
    fake_agy = Path.join(tmp, "fake-agy")

    File.write!(fake_agy, """
    #!/usr/bin/env bash
    set -euo pipefail
    printf '%s\\n' "$@" > "#{args_file}"
    echo '{"event":"init","conversation_id":"conv-w-1","init":{"model":"gemini-pro-orchestrator-neon"}}'
    echo '{"event":"result","result":{"conversation_id":"conv-w-1","status":"SUCCESS","response":"ok","usage":{"input_tokens":100,"output_tokens":20,"total_tokens":120}}}'
    """)

    File.chmod!(fake_agy, 0o755)

    settings = %{"orchestrator" => %{"planner" => "gemini-4-neon-xhigh", "executor" => "gemini-helium-medium"}}

    task = %{
      "kind" => "agent",
      "lease_id" => "l-orch",
      "work_item" => "CR-99",
      "provider" => "agy",
      "model" => "gemini-pro-orchestrator-neon",
      "effort" => "medium",
      "settings_json" => settings,
      "mode" => "auto",
      "prompt" => "hello"
    }

    emit = fn _type, _payload -> :ok end

    assert {:ok, %{"status" => "ok", "observed_model" => "gemini-pro-orchestrator-neon"}} =
             Executor.run_task(task, tmp, emit, providers: %{"agy" => %{"command" => fake_agy}})

    argv = args_file |> File.read!() |> String.split("\n", trim: true)
    refute "--effort" in argv
    idx = Enum.find_index(argv, &(&1 == "--settings"))
    assert is_integer(idx)
    assert Jason.decode!(Enum.at(argv, idx + 1)) == settings
  end
end
