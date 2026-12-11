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
end
