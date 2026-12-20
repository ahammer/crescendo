defmodule CrescendoMaster.ClusterMtlsTest do
  use ExUnit.Case, async: false

  alias CrescendoCore.Cluster.TLS
  alias CrescendoMaster.Cluster.{ControlPlug, LeaseManager, NodeRegistry}
  alias CrescendoWorker.Client

  setup do
    tmp = Path.join(System.tmp_dir!(), "crescendo_mtls_#{System.unique_integer([:positive])}")
    pki = Path.join(tmp, "pki")
    ws_root = Path.join(tmp, "worker_ws")
    art_root = Path.join(tmp, "artifacts")
    File.mkdir_p!(ws_root)

    {:ok, %{ca_cert: ca}} = TLS.init_ca(pki)
    {:ok, %{cert: srv_cert, key: srv_key}} = TLS.issue_server_cert(pki, "crescendo-master", sans: ["DNS:localhost", "IP:127.0.0.1"])
    {:ok, %{cert: cli_cert, key: cli_key}} = TLS.issue_client_cert(pki, "mac-studio")

    {:ok, reg} = NodeRegistry.start_link(name: :"reg_#{System.unique_integer([:positive])}")

    {:ok, lm} =
      LeaseManager.start_link(
        name: :"lm_#{System.unique_integer([:positive])}",
        registry: reg,
        artifacts_root: art_root,
        lease_grace_ms: 200
      )

    ssl_opts = TLS.server_ssl_opts(%{cacertfile: ca, certfile: srv_cert, keyfile: srv_key})

    plug_opts = [
      registry: reg,
      lease_manager: lm,
      lease_grace_ms: 200,
      rpc_handler: fn msg, ctx ->
        %{"jsonrpc" => "2.0", "id" => msg["id"], "result" => %{"peer" => ctx.peer_cn}}
      end
    ]

    bandit_opts = [
      plug: {ControlPlug, plug_opts},
      scheme: :https,
      ip: {127, 0, 0, 1},
      port: 0,
      thousand_island_options: [transport_options: ssl_opts]
    ]

    server = start_supervised!({Bandit, bandit_opts})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    on_exit(fn -> File.rm_rf!(tmp) end)

    {:ok,
     tmp: tmp,
     port: port,
     reg: reg,
     lm: lm,
     ws_root: ws_root,
     art_root: art_root,
     ca: ca,
     cli_tls: %{cacertfile: ca, certfile: cli_cert, keyfile: cli_key}}
  end

  test "mTLS worker registers with CN identity, executes assigned workstream, and handles remote RPC", ctx do
    worker_cfg = %{
      node_id: "mac-studio",
      master_url: "wss://127.0.0.1:#{ctx.port}/cluster/ws",
      rpc_url: "https://127.0.0.1:#{ctx.port}/cluster/rpc",
      artifact_base_url: "https://127.0.0.1:#{ctx.port}/cluster/artifacts",
      tls: ctx.cli_tls,
      workspace_root: ctx.ws_root,
      slots: 2,
      priority: 50,
      capabilities: ["macos", "metal", "xcode"],
      locks: %{"gpu" => 1},
      providers: %{}
    }

    {:ok, worker} = Client.start_link(config: worker_cfg, heartbeat_ms: 60_000, verify_hostname: false)
    on_exit(fn -> if Process.alive?(worker), do: GenServer.stop(worker) end)

    # Wait for node registration via mTLS CN (including disk telemetry)
    node = wait_until(fn -> NodeRegistry.get_node("mac-studio", ctx.reg) end)
    assert node.node_id == "mac-studio"
    assert node.status == :online
    assert "xcode" in node.capabilities
    assert is_map(node.disk) and node.disk["total_bytes"] > 0

    # Dispatch a real command workstream over mTLS WebSocket that produces a PNG screenshot
    png_b64 = Base.encode64(<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0::640>>)

    task = %{
      "kind" => "command",
      "work_item" => "CR-42",
      "command" => "python3 -c \"import base64; open('frame.png', 'wb').write(base64.b64decode('#{png_b64}'))\" && echo verified_on_worker"
    }

    {:ok, lease_id} = LeaseManager.dispatch("mac-studio", task, self(), server: ctx.lm)

    assert_receive {:lease_update, ^lease_id, "task.ack", _}, 5_000
    assert_receive {:lease_update, ^lease_id, "task.turn_result", %{"status" => "ok", "text" => text}}, 5_000
    assert String.trim(text) == "verified_on_worker"

    # Verify image artifact was auto-harvested and uploaded over mTLS PUT /cluster/artifacts/:lease_id/:name
    lease_art_dir = Path.join(ctx.art_root, lease_id)
    assert File.dir?(lease_art_dir)
    assert Enum.any?(File.ls!(lease_art_dir), &String.ends_with?(&1, "frame.png"))

    # Verify remote workspace.remove cleans up the completed workspace on the worker
    ws_path = Path.join(ctx.ws_root, "CR-42")
    assert File.dir?(ws_path)
    assert NodeRegistry.broadcast_frame("workspace.remove", %{"workspace_keys" => ["CR-42"]}, ctx.reg) == 1
    assert wait_until(fn -> if File.exists?(ws_path), do: nil, else: :removed end) == :removed

    # Verify remote mTLS RPC endpoint binds peer CN
    ssl_client = TLS.client_ssl_opts(ctx.cli_tls, verify_hostname: false)

    assert {:ok, %{"result" => %{"peer" => "mac-studio"}}} =
             CrescendoCore.MCP.RemoteProxy.forward(worker_cfg.rpc_url, %{"jsonrpc" => "2.0", "id" => 7, "method" => "ping"}, ssl_client)

    # Reject connection from an untrusted CA
    rogue_pki = Path.join(ctx.tmp, "rogue")
    {:ok, _} = TLS.init_ca(rogue_pki)
    {:ok, %{cert: r_cert, key: r_key}} = TLS.issue_client_cert(rogue_pki, "evil-node")
    rogue_ssl = TLS.client_ssl_opts(%{cacertfile: ctx.ca, certfile: r_cert, keyfile: r_key}, verify_hostname: false)
    assert {:error, _} = CrescendoCore.MCP.RemoteProxy.forward(worker_cfg.rpc_url, %{"id" => 1}, rogue_ssl)
  end

  test "orphan lease recovers cleanly after disconnect grace window expires", ctx do
    worker_cfg = %{
      node_id: "mac-studio",
      master_url: "wss://127.0.0.1:#{ctx.port}/cluster/ws",
      rpc_url: "https://127.0.0.1:#{ctx.port}/cluster/rpc",
      artifact_base_url: "https://127.0.0.1:#{ctx.port}/cluster/artifacts",
      tls: ctx.cli_tls,
      workspace_root: ctx.ws_root,
      slots: 2,
      priority: 50,
      capabilities: ["macos"],
      locks: %{},
      providers: %{}
    }

    {:ok, worker} = Client.start_link(config: worker_cfg, heartbeat_ms: 60_000, verify_hostname: false)
    Process.unlink(worker)
    _ = wait_until(fn -> NodeRegistry.get_node("mac-studio", ctx.reg) end)

    {:ok, lease_id} =
      LeaseManager.dispatch("mac-studio", %{"kind" => "command", "work_item" => "CR-99", "command" => "sleep 5"}, self(), server: ctx.lm)

    assert_receive {:lease_update, ^lease_id, "task.ack", _}, 5_000

    # Kill worker abruptly; grace window (200ms) expires and notifies owner without crashing
    GenServer.stop(worker, :kill)
    assert_receive {:lease_disconnected, ^lease_id, "mac-studio"}, 2_000
  end

  defp wait_until(fun, attempts \\ 40) do
    case fun.() do
      nil when attempts > 0 ->
        Process.sleep(50)
        wait_until(fun, attempts - 1)

      val ->
        val
    end
  end
end
