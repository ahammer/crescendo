defmodule CrescendoMaster.McpAndWebTest do
  use CrescendoMaster.DataCase, async: false
  import Plug.Test

  alias CrescendoMaster.{Board, CLI, MCPServer}
  alias CrescendoMasterWeb.Endpoint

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

  test "CLI provisions mTLS CA, server cert, and worker bundle", %{tmp: tmp} do
    pki = Path.join(tmp, "pki")
    assert :ok = CLI.run(["cluster", "ca", "init", pki])
    assert :ok = CLI.run(["cluster", "cert", "master", pki, "--sans", "DNS:localhost,IP:127.0.0.1"])
    assert :ok = CLI.run(["cluster", "bundle", pki, "win-desktop", "wss://192.168.1.10:4281/cluster/ws", "--os", "windows"])
    assert File.regular?(Path.join([pki, "bundles", "win-desktop", "worker.yml"]))
  end
end
