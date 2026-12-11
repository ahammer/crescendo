defmodule CrescendoMaster.Cluster.ControlSocket do
  @moduledoc """
  Authenticated `WebSock` handler for remote macOS/Windows/Linux worker connections
  on Master's private mTLS port (`:4281`).
  """

  @behaviour WebSock
  require Logger

  alias CrescendoCore.Cluster.Protocol
  alias CrescendoMaster.Cluster.{LeaseManager, NodeRegistry}

  @impl true
  def init(opts) do
    {:ok,
     %{
       peer_cn: Keyword.fetch!(opts, :peer_cn),
       registry: Keyword.get(opts, :registry, NodeRegistry),
       lease_manager: Keyword.get(opts, :lease_manager, LeaseManager),
       heartbeat_interval_ms: Keyword.get(opts, :heartbeat_interval_ms, 15_000),
       lease_grace_ms: Keyword.get(opts, :lease_grace_ms, 60_000),
       node_id: nil
     }}
  end

  @impl true
  def handle_in({text, [opcode: :text]}, state) do
    case Protocol.decode(text) do
      {:ok, frame} -> handle_frame(frame, state)
      {:error, reason} -> {:push, {:close, 1008, "invalid frame: #{inspect(reason)}"}, state}
    end
  end

  def handle_in(_, state), do: {:ok, state}

  @impl true
  def handle_info({:cluster_send, type, payload}, state) do
    {:push, {:text, Protocol.encode!(type, payload)}, state}
  end

  def handle_info(_, state), do: {:ok, state}

  @impl true
  def terminate(_reason, %{node_id: node_id, lease_manager: lm}) when is_binary(node_id) do
    LeaseManager.node_disconnected(node_id, lm)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp handle_frame(%{type: "node.hello", payload: payload}, state) do
    # Cryptographically pin node_id to the verified mTLS client certificate CN.
    node_id = state.peer_cn

    {:ok, _node} =
      NodeRegistry.register_node(
        Map.merge(payload, %{
          node_id: node_id,
          transport: :websocket,
          socket_pid: self()
        }),
        state.registry
      )

    reported = List.wrap(payload["active_leases"] || [])
    {accepted, to_cancel} = LeaseManager.reconcile_node(node_id, reported, state.lease_manager)

    welcome =
      Protocol.encode!("node.welcome", %{
        "node_id" => node_id,
        "heartbeat_interval_ms" => state.heartbeat_interval_ms,
        "lease_grace_ms" => state.lease_grace_ms,
        "accepted_leases" => accepted,
        "cancel_leases" => to_cancel
      })

    Logger.info("Cluster worker #{node_id} connected (os=#{payload["os"]}, accepted_leases=#{length(accepted)})")
    {:push, {:text, welcome}, %{state | node_id: node_id}}
  end

  defp handle_frame(%{type: "node.heartbeat", payload: payload}, %{node_id: node_id} = state) when is_binary(node_id) do
    NodeRegistry.heartbeat(node_id, payload, state.registry)
    {:ok, state}
  end

  defp handle_frame(%{type: type, payload: payload}, %{node_id: node_id} = state)
       when is_binary(node_id) and type in ["task.ack", "task.phase", "task.event", "task.turn_result"] do
    LeaseManager.handle_worker_frame(node_id, type, payload, state.lease_manager)
    {:ok, state}
  end

  defp handle_frame(_frame, state), do: {:ok, state}
end
