defmodule CrescendoCore.WorkspaceAndTLSTest do
  use ExUnit.Case, async: true

  alias CrescendoCore.Cluster.{Protocol, TLS}
  alias CrescendoCore.Runtime.{Event, ProcessControl}
  alias CrescendoCore.Workspace

  setup do
    tmp = Path.join(System.tmp_dir!(), "crescendo_core_wt_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, tmp: tmp}
  end

  test "Workspace isolates paths and runs OS-aware hooks", %{tmp: tmp} do
    root = Path.join(tmp, "workspaces")
    assert {:error, {:workspace_outside_root, _, _}} = Workspace.validate_within_root(root, "/etc/passwd")

    hooks = %{
      "after_create" => "echo generic > marker.txt",
      "linux" => %{"after_create" => "echo linux_override > marker.txt"}
    }

    assert Workspace.resolve_hook_script(hooks, "after_create", :linux) == "echo linux_override > marker.txt"
    assert Workspace.resolve_hook_script(hooks, "after_create", :macos) == "echo generic > marker.txt"

    assert {:ok, ws} = Workspace.prepare(root, "CR-101 / macos", hooks: hooks)
    assert File.read!(Path.join(ws, "marker.txt")) |> String.trim() == "linux_override"
    assert :ok = Workspace.remove(root, ws)
    refute File.exists?(ws)
  end

  test "ProcessControl handles command timeouts and sanitizes RELEASE_ROOT from child PATH" do
    assert {:error, :timeout} = ProcessControl.run_shell("sleep 5", timeout_ms: 150)
    assert {:ok, {"hello\n", 0}} = ProcessControl.run_shell("echo hello", timeout_ms: 5_000)

    # stdin: :null sends immediate EOF so commands reading stdin (like `codex exec`) never hang
    assert {:ok, {"", 0}} = ProcessControl.run("cat", [], stdin: :null, timeout_ms: 2_000)

    old_root = System.get_env("RELEASE_ROOT")
    old_path = System.get_env("PATH")

    try do
      System.put_env("RELEASE_ROOT", "/opt/fake-release")
      System.put_env("PATH", "/opt/fake-release/erts-16/bin:/opt/fake-release/bin:" <> (old_path || ""))
      assert {:ok, {out, 0}} = ProcessControl.run_shell("echo \"$PATH|$RELEASE_ROOT\"", timeout_ms: 5_000)
      refute String.contains?(out, "/opt/fake-release")
    after
      if old_root, do: System.put_env("RELEASE_ROOT", old_root), else: System.delete_env("RELEASE_ROOT")
      if old_path, do: System.put_env("PATH", old_path)
    end
  end

  test "Cluster.TLS generates CA, server cert, client cert, CN extraction, and worker bundle", %{tmp: tmp} do
    pki = Path.join(tmp, "pki")
    assert {:ok, %{ca_cert: ca}} = TLS.init_ca(pki)
    assert File.regular?(ca)

    assert {:ok, %{cert: srv_cert}} = TLS.issue_server_cert(pki, "crescendo-master", sans: ["DNS:localhost", "IP:127.0.0.1"])
    assert File.regular?(srv_cert)

    assert {:ok, bundle_dir} =
             TLS.create_worker_bundle(pki, "mac-studio", "wss://127.0.0.1:4281/cluster/ws",
               os: "macos",
               capabilities: ["macos", "metal", "xcode"]
             )

    assert File.regular?(Path.join(bundle_dir, "ca.pem"))
    assert File.regular?(Path.join(bundle_dir, "node.pem"))
    assert File.regular?(Path.join(bundle_dir, "node.key"))
    assert File.regular?(Path.join(bundle_dir, "worker.yml"))

    # Verify CN extraction from issued client cert PEM -> DER
    [{:Certificate, der, :not_encrypted}] = bundle_dir |> Path.join("node.pem") |> File.read!() |> :public_key.pem_decode()
    assert {:ok, "mac-studio"} = TLS.extract_cn_from_der(der)
  end

  test "Cluster.Protocol encodes and decodes versioned v1 frames" do
    assert {:ok, json} = Protocol.encode("node.hello", %{"node_id" => "win-desktop"}, "req-1")
    assert {:ok, frame} = Protocol.decode(json)
    assert frame.v == 1
    assert frame.type == "node.hello"
    assert frame.id == "req-1"
    assert frame.payload["node_id"] == "win-desktop"

    assert {:error, :unknown_frame_type} = Protocol.decode(~s({"v":1,"type":"evil.op","payload":{}}))
    assert {:error, {:unsupported_protocol_version, 99}} = Protocol.decode(~s({"v":99,"type":"node.hello","payload":{}}))
  end

  test "ProcessControl retain_tail_bytes and retain_head_bytes bound output without killing commands" do
    assert {:ok, {tail, 0}} =
             ProcessControl.run_shell("printf '0123456789abcdefghijklmnopqrstuvwxyz'",
               timeout_ms: 5_000,
               retain_tail_bytes: 10
             )

    assert tail == "qrstuvwxyz"

    assert {:ok, {head, 0}} =
             ProcessControl.run_shell("printf '0123456789abcdefghijklmnopqrstuvwxyz'",
               timeout_ms: 5_000,
               retain_head_bytes: 10
             )

    assert head == "0123456789"
  end

  test "Event.to_map/1 safely serializes non-JSON tuple payloads" do
    ev = Event.new(:turn_completed, :agy, %{error: {:exit_status, 2}, nested: %{code: {:bad, 1}}})
    map = Event.to_map(ev)
    assert {:ok, encoded} = Jason.encode(map)
    assert String.contains?(encoded, "exit_status")
  end
end
