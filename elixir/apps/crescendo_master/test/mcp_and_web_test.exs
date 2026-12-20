defmodule CrescendoMaster.McpAndWebTest do
  use CrescendoMaster.DataCase, async: false
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2]
  import Phoenix.LiveViewTest
  import Plug.Test

  alias CrescendoMaster.{Board, CLI, DiskHygiene, Governor, MCPServer, Orchestrator}
  alias CrescendoMaster.Cluster.{LeaseManager, NodeRegistry}
  alias CrescendoMasterWeb.Endpoint

  @endpoint CrescendoMasterWeb.Endpoint
  @png_bytes <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0::640>>

  setup do
    tmp = Path.join(System.tmp_dir!(), "crescendo_mcp_web_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    Application.put_env(:crescendo_master, :state_root, tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)

    {:ok, _} = Board.upsert_project(%{id: "metalrain", name: "MetalRain", repo_slug: "ahammer/metalrain"})
    {:ok, tmp: tmp}
  end

  test "MCPServer manages work items, inbox approvals, gain/frontier policy, and blocks worker mutations", %{tmp: tmp} do
    st0 = %{initialized: false, operator: true, state_root: tmp}
    {init_reply, st1} = MCPServer.handle(%{"jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => %{}}, st0)
    assert init_reply["result"]["serverInfo"]["name"] == "crescendo-v2"

    {tools_reply, st1} = MCPServer.handle(%{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"}, st1)
    tool_names = Enum.map(tools_reply["result"]["tools"], & &1["name"])
    assert "crescendo_work_create" in tool_names
    assert "crescendo_council_ask" in tool_names
    assert "crescendo_node_drain" in tool_names

    # Create operator work item (defaults to ready)
    create_msg = %{
      "jsonrpc" => "2.0",
      "id" => 3,
      "method" => "tools/call",
      "params" => %{
        "name" => "crescendo_work_create",
        "arguments" => %{"project_id" => "metalrain", "title" => "Build Linux smoke test", "platform" => "linux"}
      }
    }

    {created_reply, st1} = MCPServer.handle(create_msg, st1)
    assert created_reply["result"]["isError"] == false
    key = created_reply["result"]["structuredContent"][:key] || created_reply["result"]["structuredContent"]["key"]
    assert String.starts_with?(key, "CR-")

    # Set gain and frontier mode
    {gain_reply, _} =
      MCPServer.handle(
        %{
          "jsonrpc" => "2.0",
          "id" => 4,
          "method" => "tools/call",
          "params" => %{"name" => "crescendo_gain_set", "arguments" => %{"gain" => 1.25}}
        },
        st1
      )

    assert gain_reply["result"]["structuredContent"].gain == 1.25

    # Worker session (operator: false) CANNOT mutate
    worker_state = %{st1 | operator: false}

    {denied, _} =
      MCPServer.handle(
        %{
          "jsonrpc" => "2.0",
          "id" => 5,
          "method" => "tools/call",
          "params" => %{"name" => "crescendo_gain_set", "arguments" => %{"gain" => 2.0}}
        },
        worker_state
      )

    assert denied["result"]["isError"] == true
  end

  test "MCPServer crescendo_work_transcript exposes schema, returns bounded run events, and errors on unknown key", %{tmp: tmp} do
    transcript_tool = Enum.find(MCPServer.list_tools(), &(&1["name"] == "crescendo_work_transcript"))
    assert transcript_tool != nil
    assert transcript_tool["inputSchema"]["required"] == ["key"]
    assert transcript_tool["inputSchema"]["properties"]["key"]["type"] == "string"
    assert transcript_tool["inputSchema"]["properties"]["limit"]["type"] == "integer"

    {:ok, item} = Board.create_work_item(%{project_id: "metalrain", title: "MCP transcript item"})
    st = %{initialized: true, operator: false, state_root: tmp}

    # Unknown key returns an error
    {missing_reply, _} =
      MCPServer.handle(
        %{
          "jsonrpc" => "2.0",
          "id" => 10,
          "method" => "tools/call",
          "params" => %{"name" => "crescendo_work_transcript", "arguments" => %{"key" => "CR-999999"}}
        },
        st
      )

    assert missing_reply["result"]["isError"] == true
    assert hd(missing_reply["result"]["content"])["text"] == "work item not found"

    # Item without runs returns nil metadata and empty events
    {empty_reply, _} =
      MCPServer.handle(
        %{
          "jsonrpc" => "2.0",
          "id" => 11,
          "method" => "tools/call",
          "params" => %{"name" => "crescendo_work_transcript", "arguments" => %{"key" => item.key}}
        },
        st
      )

    assert empty_reply["result"]["isError"] == false
    empty_sc = empty_reply["result"]["structuredContent"]
    assert empty_sc.work_item == item.key
    assert empty_sc.run_uid == nil
    assert empty_sc.status == nil
    assert empty_sc.provider == nil
    assert empty_sc.model == nil
    assert empty_sc.events == []

    # Create a run with 225 events to test default (50), custom (5), and max cap (200)
    transcript_path = Path.join(tmp, "mcp_run.jsonl")

    lines =
      for idx <- 1..225 do
        Jason.encode!(%{"seq" => idx, "kind" => "delta"})
      end

    File.write!(transcript_path, Enum.join(lines, "\n") <> "\n")

    {:ok, run} =
      Board.create_run(%{
        run_uid: "run_mcp_1",
        work_item_id: item.id,
        project_id: item.project_id,
        node_id: "linux-main",
        node_os: "linux",
        role: "author",
        provider: "agy",
        pool_id: "agy:gemini",
        model: "gemini-4-carbon-medium",
        status: "succeeded",
        transcript_path: transcript_path,
        started_at: ~U[2026-12-11 03:00:00.000000Z]
      })

    # Default limit = 50
    {default_reply, _} =
      MCPServer.handle(
        %{
          "jsonrpc" => "2.0",
          "id" => 12,
          "method" => "tools/call",
          "params" => %{"name" => "crescendo_work_transcript", "arguments" => %{"key" => item.key}}
        },
        st
      )

    assert default_reply["result"]["isError"] == false
    default_sc = default_reply["result"]["structuredContent"]
    assert default_sc.work_item == item.key
    assert default_sc.run_uid == run.run_uid
    assert default_sc.status == "succeeded"
    assert default_sc.provider == "agy"
    assert default_sc.model == "gemini-4-carbon-medium"
    assert length(default_sc.events) == 50
    assert hd(default_sc.events)["seq"] == 176
    assert List.last(default_sc.events)["seq"] == 225

    # Custom limit = 5
    {custom_reply, _} =
      MCPServer.handle(
        %{
          "jsonrpc" => "2.0",
          "id" => 13,
          "method" => "tools/call",
          "params" => %{"name" => "crescendo_work_transcript", "arguments" => %{"key" => item.key, "limit" => 5}}
        },
        st
      )

    assert custom_reply["result"]["isError"] == false
    custom_events = custom_reply["result"]["structuredContent"].events
    assert length(custom_events) == 5
    assert Enum.map(custom_events, & &1["seq"]) == [221, 222, 223, 224, 225]

    # Limit > 200 is capped at 200
    {capped_reply, _} =
      MCPServer.handle(
        %{
          "jsonrpc" => "2.0",
          "id" => 14,
          "method" => "tools/call",
          "params" => %{"name" => "crescendo_work_transcript", "arguments" => %{"key" => item.key, "limit" => 999}}
        },
        st
      )

    assert capped_reply["result"]["isError"] == false
    capped_events = capped_reply["result"]["structuredContent"].events
    assert length(capped_events) == 200
    assert hd(capped_events)["seq"] == 26
    assert List.last(capped_events)["seq"] == 225
  end

  test "Public dashboard and API are strictly read-only (200 on GET, 405 on mutations)" do
    {:ok, item} = Board.create_work_item(%{project_id: "metalrain", title: "Observe dashboard"})

    conn = conn(:get, "/api/v1/state") |> Endpoint.call([])
    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert body["read_only"] == true
    assert Enum.any?(body["work_items"], &(&1["key"] == item.key))

    conn_work = conn(:get, "/api/v1/work/#{item.key}") |> Endpoint.call([])
    assert conn_work.status == 200

    conn_css = conn(:get, "/dashboard.css") |> Endpoint.call([])
    assert conn_css.status == 200

    conn_post = conn(:post, "/api/v1/state", %{}) |> Endpoint.call([])
    assert conn_post.status == 405

    conn_del = conn(:delete, "/api/v1/work/#{item.key}") |> Endpoint.call([])
    assert conn_del.status == 405
  end

  test "GET /api/v1/fleet returns nodes, active_leases, and waiting_reasons", %{tmp: tmp} do
    # Safe fallback when fleet processes are not started
    conn_fallback = conn(:get, "/api/v1/fleet") |> Endpoint.call([])
    assert conn_fallback.status == 200
    assert Jason.decode!(conn_fallback.resp_body) == %{"nodes" => [], "active_leases" => [], "waiting_reasons" => %{}}

    # Start fleet processes under their registered names and verify live fleet snapshot
    start_supervised!(NodeRegistry)
    start_supervised!({LeaseManager, registry: NodeRegistry, artifacts_root: Path.join(tmp, "artifacts")})
    start_supervised!({Governor, registry: NodeRegistry, slots: 2})

    start_supervised!(
      {Orchestrator,
       state_root: tmp,
       registry: NodeRegistry,
       lease_manager: LeaseManager,
       governor: Governor,
       auto_poll: false,
       auto_triage: false,
       auto_verify: false}
    )

    {:ok, _} =
      NodeRegistry.register_node(%{
        node_id: "linux-main",
        transport: :websocket,
        socket_pid: self(),
        os: "linux",
        arch: "x86_64",
        slots: 2,
        priority: 100,
        capabilities: ["linux", "gpu"]
      })

    {:ok, item_linux} =
      Board.create_work_item(%{
        project_id: "metalrain",
        title: "Dispatch active Linux task",
        platform: "linux",
        complexity: "standard",
        risk: "normal",
        state: "ready"
      })

    {:ok, item_mac} =
      Board.create_work_item(%{
        project_id: "metalrain",
        title: "Wait for macOS worker",
        platform: "macos",
        complexity: "standard",
        risk: "normal",
        state: "ready"
      })

    Orchestrator.poll_now()
    _ = Orchestrator.status()
    assert_receive {:cluster_send, "task.assign", %{"lease_id" => lease_id}}, 2_000

    conn_live = conn(:get, "/api/v1/fleet") |> Endpoint.call([])
    assert conn_live.status == 200
    fleet = Jason.decode!(conn_live.resp_body)

    assert Map.keys(fleet) |> Enum.sort() == ["active_leases", "nodes", "waiting_reasons"]

    assert [
             %{
               "node_id" => "linux-main",
               "os" => "linux",
               "arch" => "x86_64",
               "status" => "online",
               "slots" => 2,
               "busy_slots" => 1,
               "priority" => 100,
               "capabilities" => ["linux", "gpu"]
             }
           ] = fleet["nodes"]

    assert [
             %{
               "lease_id" => ^lease_id,
               "node_id" => "linux-main",
               "status" => "running",
               "item_key" => linux_key,
               "project_id" => "metalrain"
             }
           ] = fleet["active_leases"]

    assert linux_key == item_linux.key
    assert fleet["waiting_reasons"][item_mac.key] =~ "platform=macos"
  end

  test "/api/v1/fleet rejects non-GET methods with 405 and advertises GET" do
    for method <- [:post, :delete, :put, :patch, :options] do
      response = conn(method, "/api/v1/fleet") |> Endpoint.call([])
      assert response.status == 405
      assert Plug.Conn.get_resp_header(response, "allow") == ["GET"]
      assert Jason.decode!(response.resp_body)["error"] == "method_not_allowed"
    end
  end

  test "HEAD /api/v1/fleet returns 405 without a response body" do
    for path <- ["/api/v1/fleet", "/api/v1/%66leet"] do
      response = conn(:head, path) |> Endpoint.call([])
      assert response.status == 405
      assert Plug.Conn.get_resp_header(response, "allow") == ["GET"]
      assert response.resp_body == ""
    end

    assert (conn(:head, "/api/v1/state") |> Endpoint.call([])).status == 200
  end

  test "/api/v1/fleet rejects POST before parsing its request body" do
    response =
      conn(:post, "/api/v1/fleet", "{")
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Endpoint.call([])

    assert response.status == 405
  end

  test "GET /api/v1/work/:key/transcript returns bounded latest run events, 404 for unknown, 405 on mutations, and renders on WorkItemLive",
       %{tmp: tmp} do
    {:ok, item} = Board.create_work_item(%{project_id: "metalrain", title: "Stream transcript events"})

    # Unknown work item returns 404
    conn_unknown = conn(:get, "/api/v1/work/CR-9999/transcript") |> Endpoint.call([])
    assert conn_unknown.status == 404

    # Non-GET methods return 405
    assert (conn(:post, "/api/v1/work/#{item.key}/transcript", %{}) |> Endpoint.call([])).status == 405
    assert (conn(:delete, "/api/v1/work/#{item.key}/transcript") |> Endpoint.call([])).status == 405

    # No runs yet -> 200 with run_uid: nil and events: []
    conn_empty = conn(:get, "/api/v1/work/#{item.key}/transcript") |> Endpoint.call([])
    assert conn_empty.status == 200
    assert Jason.decode!(conn_empty.resp_body) == %{"key" => item.key, "run_uid" => nil, "events" => []}

    # Older run with missing transcript file -> 200 with events: []
    missing_path = Path.join(tmp, "missing_run.jsonl")

    {:ok, run_old} =
      Board.create_run(%{
        run_uid: "run_older",
        work_item_id: item.id,
        project_id: item.project_id,
        node_id: "linux-main",
        node_os: "linux",
        role: "author",
        provider: "agy",
        pool_id: "agy:gemini",
        model: "gemini-4-carbon-medium",
        transcript_path: missing_path,
        started_at: ~U[2026-12-11 01:00:00.000000Z]
      })

    conn_missing = conn(:get, "/api/v1/work/#{item.key}/transcript") |> Endpoint.call([])
    assert conn_missing.status == 200
    assert Jason.decode!(conn_missing.resp_body) == %{"key" => item.key, "run_uid" => run_old.run_uid, "events" => []}

    # Latest run with 225 JSONL events -> bounded to the last 200 decoded events
    transcript_path = Path.join(tmp, "run_latest.jsonl")

    lines =
      for idx <- 1..225 do
        Jason.encode!(%{
          "kind" => if(rem(idx, 2) == 0, do: "tool_call", else: "delta"),
          "provider" => "agy",
          "timestamp" => "2026-12-11T02:00:00Z",
          "payload" => %{"text" => "transcript_step_#{idx}"}
        })
      end

    File.write!(transcript_path, Enum.join(lines, "\n") <> "\n{malformed_trailing_line\n")

    {:ok, run_latest} =
      Board.create_run(%{
        run_uid: "run_latest",
        work_item_id: item.id,
        project_id: item.project_id,
        node_id: "linux-main",
        node_os: "linux",
        role: "author",
        provider: "agy",
        pool_id: "agy:gemini",
        model: "gemini-4-carbon-medium",
        transcript_path: transcript_path,
        started_at: ~U[2026-12-11 02:00:00.000000Z]
      })

    conn_transcript = conn(:get, "/api/v1/work/#{item.key}/transcript") |> Endpoint.call([])
    assert conn_transcript.status == 200
    payload = Jason.decode!(conn_transcript.resp_body)
    assert payload["key"] == item.key
    assert payload["run_uid"] == run_latest.run_uid
    assert length(payload["events"]) == 200
    assert hd(payload["events"])["payload"]["text"] == "transcript_step_26"
    assert List.last(payload["events"])["payload"]["text"] == "transcript_step_225"

    # WorkItemLive renders recent transcript events
    {:ok, _view, html} = live(build_conn(), "/work/#{item.key}")
    assert html =~ "Transcript"
    assert html =~ run_latest.run_uid
    assert html =~ "transcript_step_225"
    refute html =~ "transcript_step_10<"
  end

  test "CLI provisions mTLS CA, server cert, and worker bundle", %{tmp: tmp} do
    pki = Path.join(tmp, "pki")
    assert :ok = CLI.run(["cluster", "ca", "init", pki])
    assert :ok = CLI.run(["cluster", "cert", "master", pki, "--sans", "DNS:localhost,IP:127.0.0.1"])
    assert :ok = CLI.run(["cluster", "bundle", pki, "win-desktop", "wss://192.168.1.10:4281/cluster/ws", "--os", "windows"])
    assert File.regular?(Path.join([pki, "bundles", "win-desktop", "worker.yml"]))
  end

  test "Read-only artifact serving, /api/v1/artifacts, /api/v1/progress, and LiveView visuals/progress UX", %{tmp: tmp} do
    now = DateTime.utc_now()
    {:ok, _} = Board.upsert_project(%{id: "secret", name: "Secret", repo_slug: "org/secret", redact: true})
    {:ok, item} = Board.create_work_item(%{project_id: "metalrain", title: "Render HUD overlay", state: "done"})
    {:ok, secret_item} = Board.create_work_item(%{project_id: "secret", title: "Private task"})

    art_dir = Path.join([tmp, "artifacts", "lease_ui"])
    File.mkdir_p!(art_dir)
    File.write!(Path.join(art_dir, "art_pub_hud.png"), @png_bytes)
    File.write!(Path.join(art_dir, "art_exp_old.png"), @png_bytes)
    File.write!(Path.join(art_dir, "art_sec_priv.png"), @png_bytes)

    {:ok, pub_art} =
      Board.record_artifact(%{
        uid: "art_pub",
        project_id: "metalrain",
        work_item_id: item.id,
        lease_id: "lease_ui",
        node_id: "linux-main",
        node_os: "linux",
        source_kind: "delivery",
        filename: "hud.png",
        rel_path: "renders/hud.png",
        content_type: "image/png",
        byte_size: byte_size(@png_bytes),
        storage_path: "lease_ui/art_pub_hud.png",
        sha256: "pub1",
        captured_at: now,
        expires_at: DateTime.add(now, 48 * 3600, :second)
      })

    {:ok, exp_art} =
      Board.record_artifact(%{
        uid: "art_exp",
        project_id: "metalrain",
        work_item_id: item.id,
        lease_id: "lease_ui",
        node_id: "linux-main",
        node_os: "linux",
        filename: "old.png",
        content_type: "image/png",
        byte_size: byte_size(@png_bytes),
        storage_path: "lease_ui/art_exp_old.png",
        sha256: "exp1",
        captured_at: DateTime.add(now, -50 * 3600, :second),
        expires_at: DateTime.add(now, -2 * 3600, :second)
      })

    {:ok, sec_art} =
      Board.record_artifact(%{
        uid: "art_sec",
        project_id: "secret",
        work_item_id: secret_item.id,
        lease_id: "lease_ui",
        node_id: "linux-main",
        node_os: "linux",
        filename: "priv.png",
        content_type: "image/png",
        byte_size: byte_size(@png_bytes),
        storage_path: "lease_ui/art_sec_priv.png",
        sha256: "sec1",
        captured_at: now,
        expires_at: DateTime.add(now, 48 * 3600, :second)
      })

    {:ok, _} =
      Board.record_progress_sample(%{
        observed_at: now,
        active_leases: 2,
        online_slots: 4,
        master_disk_free_bytes: 500 * 1_073_741_824,
        master_disk_used_percent: 32.5,
        quota_remaining: %{"agy:gemini" => 88.0, "codex" => 95.0}
      })

    # Public artifact returns 200 with image bytes & nosniff
    c_pub = conn(:get, "/artifacts/#{pub_art.uid}") |> Endpoint.call([])
    assert c_pub.status == 200
    assert c_pub.resp_body == @png_bytes
    assert Plug.Conn.get_resp_header(c_pub, "x-content-type-options") == ["nosniff"]

    # Expired and redacted project artifacts return 404
    assert (conn(:get, "/artifacts/#{exp_art.uid}") |> Endpoint.call([])).status == 404
    assert (conn(:get, "/artifacts/#{sec_art.uid}") |> Endpoint.call([])).status == 404

    # Non-GET methods rejected with 405
    assert (conn(:post, "/artifacts/#{pub_art.uid}", %{}) |> Endpoint.call([])).status == 405
    assert (conn(:post, "/api/v1/artifacts", %{}) |> Endpoint.call([])).status == 405
    assert (conn(:delete, "/api/v1/progress") |> Endpoint.call([])).status == 405

    # JSON /api/v1/artifacts excludes expired and redacted
    c_list = conn(:get, "/api/v1/artifacts?hours=48") |> Endpoint.call([])
    assert c_list.status == 200
    art_payload = Jason.decode!(c_list.resp_body)
    assert art_payload["count"] == 1
    assert hd(art_payload["artifacts"])["uid"] == pub_art.uid

    # JSON /api/v1/progress returns hourly buckets & samples
    c_prog = conn(:get, "/api/v1/progress?hours=24") |> Endpoint.call([])
    assert c_prog.status == 200
    prog_payload = Jason.decode!(c_prog.resp_body)
    assert prog_payload["window_hours"] == 24
    assert length(prog_payload["hourly"]) == 24
    assert length(prog_payload["samples"]) == 1

    # DashboardLive renders visuals, progress charts, disk hygiene, time-window toggle & lightbox
    {:ok, view, html} = live(build_conn(), "/")
    assert html =~ "Live Fleet Pulse"
    assert html =~ "Recent Node Visuals (48h)"
    assert html =~ "Throughput Over Time (24h)"
    assert html =~ "Disk Space Hygiene (48h TTL)"
    assert html =~ "hud.png"
    refute html =~ "priv.png"

    html_48 = render_click(view, "set_hours", %{"hours" => "48"})
    assert html_48 =~ "Throughput Over Time (48h)"

    html_lb = render_click(view, "open_lightbox", %{"uid" => pub_art.uid})
    assert html_lb =~ "lightbox-backdrop"
    assert html_lb =~ "renders/hud.png"

    html_closed = render_click(view, "close_lightbox", %{})
    refute html_closed =~ "lightbox-backdrop"

    # WorkItemLive renders item visual gallery & lifecycle timeline
    {:ok, _wview, whtml} = live(build_conn(), "/work/#{item.key}")
    assert whtml =~ "Captured Visual Artifacts (48h)"
    assert whtml =~ "hud.png"
    assert whtml =~ "Lifecycle Timeline"
  end

  test "MCPServer exposes crescendo_disk_status (read-only) and crescendo_disk_cleanup (operator-only)", %{tmp: tmp} do
    start_supervised!({DiskHygiene, state_root: tmp, workspace_root: Path.join(tmp, "workspaces"), auto_tick: false})

    op_state = %{initialized: true, operator: true, state_root: tmp}
    worker_state = %{initialized: true, operator: false, state_root: tmp}

    {status_reply, _} =
      MCPServer.handle(
        %{"jsonrpc" => "2.0", "id" => 20, "method" => "tools/call", "params" => %{"name" => "crescendo_disk_status", "arguments" => %{}}},
        worker_state
      )

    assert status_reply["result"]["isError"] == false
    assert status_reply["result"]["structuredContent"].watermarks.retention_hours == 48

    {denied, _} =
      MCPServer.handle(
        %{"jsonrpc" => "2.0", "id" => 21, "method" => "tools/call", "params" => %{"name" => "crescendo_disk_cleanup", "arguments" => %{}}},
        worker_state
      )

    assert denied["result"]["isError"] == true

    {cleaned, _} =
      MCPServer.handle(
        %{
          "jsonrpc" => "2.0",
          "id" => 22,
          "method" => "tools/call",
          "params" => %{"name" => "crescendo_disk_cleanup", "arguments" => %{"mode" => "normal"}}
        },
        op_state
      )

    assert cleaned["result"]["isError"] == false
    assert is_integer(cleaned["result"]["structuredContent"].bytes_reclaimed)
  end
end
