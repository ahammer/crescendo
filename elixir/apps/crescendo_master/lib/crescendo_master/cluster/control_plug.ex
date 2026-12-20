defmodule CrescendoMaster.Cluster.ControlPlug do
  @moduledoc """
  Dedicated PRIVATE mTLS Bandit plug (`:4281`) isolated from the public read-only dashboard (`:4280`).

  Every request MUST present a valid Cluster CA client certificate (verified at TLS handshake).
  The client certificate's Common Name (`CN`) identifies the calling node/operator.

  Routes:
  - `GET /cluster/ws` — mTLS WebSocket upgrade (`ControlSocket`)
  - `PUT /cluster/artifacts/:lease_id/:name` — artifact upload from Mac/Windows workers
  - `POST /cluster/rpc` — remote MCP / `crescendo ctl` JSON-RPC endpoint
  """

  import Plug.Conn

  alias CrescendoCore.Cluster.TLS
  alias CrescendoMaster.Cluster.{ControlSocket, LeaseManager, NodeRegistry}

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    case authenticate_peer(conn, opts) do
      {:ok, peer_cn} ->
        dispatch(conn, peer_cn, opts)

      {:error, reason} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(401, Jason.encode!(%{"error" => "unauthorized", "reason" => to_string(reason)}))
    end
  end

  defp authenticate_peer(conn, opts) do
    case Plug.Conn.get_peer_data(conn) do
      %{ssl_cert: der} when is_binary(der) ->
        TLS.extract_cn_from_der(der)

      _ ->
        # Only permitted in explicitly configured non-TLS unit tests
        case Keyword.get(opts, :allow_insecure_test_cn) do
          cn when is_binary(cn) -> {:ok, cn}
          _ -> {:error, :missing_client_certificate}
        end
    end
  end

  defp dispatch(%{method: "GET", path_info: ["cluster", "ws"]} = conn, peer_cn, opts) do
    ws_opts = [
      peer_cn: peer_cn,
      registry: Keyword.get(opts, :registry, NodeRegistry),
      lease_manager: Keyword.get(opts, :lease_manager, LeaseManager),
      heartbeat_interval_ms: Keyword.get(opts, :heartbeat_interval_ms, 15_000),
      lease_grace_ms: Keyword.get(opts, :lease_grace_ms, 60_000)
    ]

    WebSockAdapter.upgrade(conn, ControlSocket, ws_opts, timeout: 60_000)
  end

  defp dispatch(%{method: "PUT", path_info: ["cluster", "artifacts", lease_id, name]} = conn, _peer_cn, opts) do
    lm = Keyword.get(opts, :lease_manager, LeaseManager)

    meta = %{
      "rel_path" => List.first(get_req_header(conn, "x-crescendo-rel-path")),
      "captured_at" => List.first(get_req_header(conn, "x-crescendo-captured-at"))
    }

    case read_body(conn, length: 16_777_216) do
      {:ok, body, conn} ->
        case LeaseManager.store_artifact_with_meta(lease_id, name, body, meta, lm) do
          {:ok, _path} ->
            conn |> put_resp_content_type("application/json") |> send_resp(201, Jason.encode!(%{"ok" => true}))

          {:error, reason} ->
            conn |> put_resp_content_type("application/json") |> send_resp(400, Jason.encode!(%{"error" => inspect(reason)}))
        end

      {:more, _partial, conn} ->
        send_resp(conn, 413, "artifact too large")
    end
  end

  defp dispatch(%{method: "POST", path_info: ["cluster", "rpc"]} = conn, peer_cn, opts) do
    rpc_handler = Keyword.get(opts, :rpc_handler, &default_rpc_handler/2)

    with {:ok, body, conn} <- read_body(conn, length: 1_048_576),
         {:ok, decoded} when is_map(decoded) <- Jason.decode(body) do
      case rpc_handler.(decoded, %{peer_cn: peer_cn}) do
        nil ->
          send_resp(conn, 204, "")

        reply when is_map(reply) ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(reply))
      end
    else
      _ ->
        conn |> put_resp_content_type("application/json") |> send_resp(400, Jason.encode!(%{"error" => "invalid_json"}))
    end
  end

  defp dispatch(conn, _peer_cn, _opts), do: send_resp(conn, 404, "not found")

  defp default_rpc_handler(msg, ctx) do
    if Code.ensure_loaded?(CrescendoMaster.MCPServer) do
      {reply, _} = CrescendoMaster.MCPServer.handle(msg, %{initialized: true, operator: true, peer_cn: ctx.peer_cn})
      reply
    else
      %{"jsonrpc" => "2.0", "id" => msg["id"], "error" => %{"code" => -32_601, "message" => "MCP server unavailable"}}
    end
  end
end
