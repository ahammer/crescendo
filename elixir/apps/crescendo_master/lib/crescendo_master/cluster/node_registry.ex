defmodule CrescendoMaster.Cluster.NodeRegistry do
  @moduledoc """
  Tracks all registered execution nodes in the cluster — both Linux Master's embedded
  local worker (`transport: :local`) and remote macOS/Windows mTLS WebSocket workers
  (`transport: :websocket`).
  """

  use GenServer
  require Logger

  @type node_info :: %{
          node_id: String.t(),
          transport: :local | :websocket,
          socket_pid: pid() | nil,
          os: String.t(),
          arch: String.t(),
          hostname: String.t(),
          slots: pos_integer(),
          priority: integer(),
          capabilities: [String.t()],
          locks: %{optional(String.t()) => pos_integer()},
          held_locks: %{optional(String.t()) => MapSet.t(String.t())},
          providers: map(),
          disk: map() | nil,
          disk_pressure: :ok | :soft | :hard,
          active_leases: MapSet.t(String.t()),
          status: :online | :draining | :offline,
          workspace_root: Path.t() | nil,
          providers_cfg: map(),
          last_seen_at: DateTime.t()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Registers or refreshes a node (local or remote mTLS WebSocket)."
  @spec register_node(map(), GenServer.server()) :: {:ok, node_info()}
  def register_node(attrs, server \\ __MODULE__), do: GenServer.call(server, {:register, attrs})

  @doc "Updates a node's heartbeat metadata."
  @spec heartbeat(String.t(), map(), GenServer.server()) :: :ok
  def heartbeat(node_id, payload, server \\ __MODULE__), do: GenServer.cast(server, {:heartbeat, node_id, payload})

  @doc "Updates a node's observed disk snapshot and computed watermark pressure (`:ok | :soft | :hard`)."
  @spec update_node_disk(String.t(), map() | nil, :ok | :soft | :hard, GenServer.server()) :: :ok
  def update_node_disk(node_id, disk, pressure, server \\ __MODULE__) do
    GenServer.cast(server, {:update_disk, node_id, disk, pressure})
  end

  @doc "Broadcasts a protocol frame to all online remote WebSocket workers."
  @spec broadcast_frame(String.t(), map(), GenServer.server()) :: non_neg_integer()
  def broadcast_frame(type, payload, server \\ __MODULE__) when is_binary(type) and is_map(payload) do
    GenServer.call(server, {:broadcast_frame, type, payload})
  end

  @doc "Marks a node draining (no new leases assigned) or online again."
  @spec set_drain(String.t(), boolean(), GenServer.server()) :: {:ok, node_info()} | {:error, :not_found}
  def set_drain(node_id, draining?, server \\ __MODULE__), do: GenServer.call(server, {:set_drain, node_id, draining?})

  @doc "Reserves a slot and optional hardware locks on `node_id` for `lease_id`."
  @spec reserve_slot(String.t(), String.t(), [String.t()], GenServer.server()) :: {:ok, node_info()} | {:error, term()}
  def reserve_slot(node_id, lease_id, required_locks \\ [], server \\ __MODULE__) do
    GenServer.call(server, {:reserve_slot, node_id, lease_id, required_locks})
  end

  @doc "Releases a slot and any hardware locks held by `lease_id` on `node_id`."
  @spec release_slot(String.t(), String.t(), GenServer.server()) :: :ok
  def release_slot(node_id, lease_id, server \\ __MODULE__) do
    GenServer.cast(server, {:release_slot, node_id, lease_id})
  end

  @doc "Lists all known nodes."
  @spec list_nodes(GenServer.server()) :: [node_info()]
  def list_nodes(server \\ __MODULE__), do: GenServer.call(server, :list_nodes)

  @doc "Gets a single node by `node_id`."
  @spec get_node(String.t(), GenServer.server()) :: node_info() | nil
  def get_node(node_id, server \\ __MODULE__), do: GenServer.call(server, {:get_node, node_id})

  @impl true
  def init(_opts) do
    {:ok, %{nodes: %{}, monitors: %{}}}
  end

  @impl true
  def handle_call({:register, attrs}, _from, state) do
    node_id = to_string(attrs[:node_id] || attrs["node_id"])
    socket_pid = attrs[:socket_pid]
    existing = Map.get(state.nodes, node_id)
    node = build_node_record(node_id, attrs, socket_pid, existing)
    monitors = maybe_monitor_socket(state.monitors, socket_pid, node_id)

    {:reply, {:ok, node}, %{state | nodes: Map.put(state.nodes, node_id, node), monitors: monitors}}
  end

  def handle_call({:set_drain, node_id, draining?}, _from, state) do
    case Map.get(state.nodes, node_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      node ->
        next_status =
          cond do
            node.status == :offline -> :offline
            draining? -> :draining
            true -> :online
          end

        updated = %{node | status: next_status}
        if is_pid(node.socket_pid), do: send(node.socket_pid, {:cluster_send, if(draining?, do: "node.drain", else: "node.undrain"), %{}})
        {:reply, {:ok, updated}, put_in(state.nodes[node_id], updated)}
    end
  end

  def handle_call({:reserve_slot, node_id, lease_id, required_locks}, _from, state) do
    case Map.get(state.nodes, node_id) do
      nil ->
        {:reply, {:error, :node_not_found}, state}

      %{status: status} when status != :online ->
        {:reply, {:error, {:node_not_online, status}}, state}

      node ->
        cond do
          MapSet.size(node.active_leases) >= node.slots ->
            {:reply, {:error, :node_full}, state}

          not locks_available?(node, required_locks) ->
            {:reply, {:error, :node_lock_busy}, state}

          true ->
            updated = %{
              node
              | active_leases: MapSet.put(node.active_leases, lease_id),
                held_locks: acquire_locks(node.held_locks, required_locks, lease_id)
            }

            {:reply, {:ok, updated}, put_in(state.nodes[node_id], updated)}
        end
    end
  end

  def handle_call(:list_nodes, _from, state) do
    nodes = state.nodes |> Map.values() |> Enum.sort_by(&{-&1.priority, &1.node_id})
    {:reply, nodes, state}
  end

  def handle_call({:get_node, node_id}, _from, state) do
    {:reply, Map.get(state.nodes, node_id), state}
  end

  def handle_call({:broadcast_frame, type, payload}, _from, state) do
    sent =
      state.nodes
      |> Map.values()
      |> Enum.count(fn node ->
        if node.transport == :websocket and node.status != :offline and is_pid(node.socket_pid) do
          send(node.socket_pid, {:cluster_send, type, payload})
          true
        else
          false
        end
      end)

    {:reply, sent, state}
  end

  @impl true
  def handle_cast({:heartbeat, node_id, payload}, state) do
    case Map.get(state.nodes, node_id) do
      nil ->
        {:noreply, state}

      node ->
        disk = Map.get(payload, "disk", node.disk)
        pressure = evaluate_disk_pressure(disk, node.disk_pressure)

        updated = %{
          node
          | providers: payload["providers"] || node.providers,
            disk: disk,
            disk_pressure: pressure,
            last_seen_at: DateTime.utc_now()
        }

        {:noreply, put_in(state.nodes[node_id], updated)}
    end
  end

  def handle_cast({:update_disk, node_id, disk, pressure}, state) do
    case Map.get(state.nodes, node_id) do
      nil ->
        {:noreply, state}

      node ->
        updated = %{node | disk: disk, disk_pressure: pressure}
        {:noreply, put_in(state.nodes[node_id], updated)}
    end
  end

  def handle_cast({:release_slot, node_id, lease_id}, state) do
    case Map.get(state.nodes, node_id) do
      nil ->
        {:noreply, state}

      node ->
        updated = %{
          node
          | active_leases: MapSet.delete(node.active_leases, lease_id),
            held_locks: release_locks(node.held_locks, lease_id)
        }

        {:noreply, put_in(state.nodes[node_id], updated)}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {node_id, rest_monitors} ->
        next_nodes =
          case Map.get(state.nodes, node_id) do
            %{socket_pid: ^pid} = node ->
              Logger.info("Cluster node #{node_id} disconnected")
              Map.put(state.nodes, node_id, %{node | status: :offline, socket_pid: nil})

            _ ->
              state.nodes
          end

        {:noreply, %{state | nodes: next_nodes, monitors: rest_monitors}}
    end
  end

  defp build_node_record(node_id, attrs, socket_pid, existing) do
    %{
      node_id: node_id,
      transport: field(attrs, :transport, :websocket),
      socket_pid: socket_pid,
      os: to_string(field(attrs, :os, "linux")),
      arch: to_string(field(attrs, :arch, "x86_64")),
      hostname: to_string(field(attrs, :hostname, node_id)),
      slots: field(attrs, :slots, 2),
      priority: field(attrs, :priority, 50),
      capabilities: List.wrap(field(attrs, :capabilities, [])),
      locks: normalize_locks(field(attrs, :locks, %{})),
      held_locks: (existing && existing.held_locks) || %{},
      providers: field(attrs, :providers, %{}),
      disk: field(attrs, :disk, existing && existing.disk),
      disk_pressure: evaluate_disk_pressure(field(attrs, :disk, existing && existing.disk), (existing && existing.disk_pressure) || :ok),
      active_leases: (existing && existing.active_leases) || MapSet.new(),
      status: if(field(attrs, :draining, false), do: :draining, else: :online),
      workspace_root: field(attrs, :workspace_root, nil),
      providers_cfg: field(attrs, :providers_cfg, %{}),
      last_seen_at: DateTime.utc_now()
    }
  end

  defp maybe_monitor_socket(monitors, pid, node_id) when is_pid(pid), do: Map.put(monitors, Process.monitor(pid), node_id)
  defp maybe_monitor_socket(monitors, _pid, _node_id), do: monitors

  defp field(map, atom_key, default) do
    case Map.fetch(map, atom_key) do
      {:ok, nil} -> Map.get(map, Atom.to_string(atom_key), default)
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(atom_key), default)
    end
  end

  defp normalize_locks(locks) when is_map(locks) do
    Map.new(locks, fn {k, v} -> {to_string(k), if(is_integer(v) and v > 0, do: v, else: 1)} end)
  end

  defp locks_available?(node, required_locks) do
    Enum.all?(required_locks, fn lock_name ->
      cap = Map.get(node.locks, lock_name, 1)
      held = node.held_locks |> Map.get(lock_name, MapSet.new()) |> MapSet.size()
      held < cap
    end)
  end

  defp acquire_locks(held_locks, required_locks, lease_id) do
    Enum.reduce(required_locks, held_locks, fn lock_name, acc ->
      Map.update(acc, lock_name, MapSet.new([lease_id]), &MapSet.put(&1, lease_id))
    end)
  end

  defp release_locks(held_locks, lease_id) do
    Map.new(held_locks, fn {k, set} -> {k, MapSet.delete(set, lease_id)} end)
  end

  defp evaluate_disk_pressure(nil, _prev), do: :ok

  defp evaluate_disk_pressure(disk, prev) when is_map(disk) do
    cfg =
      case Application.get_env(:crescendo_master, :service_config) do
        %{hygiene: h} when is_map(h) -> h
        _ -> CrescendoMaster.Config.default_hygiene()
      end

    free_bytes = disk["free_bytes"] || disk[:free_bytes]
    used_pct = disk["used_percent"] || disk[:used_percent]
    classify_pressure(free_bytes, used_pct, cfg, prev)
  end

  defp classify_pressure(free_bytes, used_pct, cfg, prev)
       when is_number(free_bytes) and is_number(used_pct) do
    free_gb = free_bytes / 1_073_741_824
    hard_free = cfg.hard_free_gb
    hard_pct = cfg.hard_used_percent
    soft_free = cfg.soft_free_gb
    soft_pct = cfg.soft_used_percent

    cond do
      free_gb < hard_free or used_pct >= hard_pct ->
        :hard

      prev == :hard and (free_gb < hard_free + 5.0 or used_pct > hard_pct - 2.0) ->
        :hard

      free_gb < soft_free or used_pct >= soft_pct ->
        :soft

      true ->
        :ok
    end
  end

  defp classify_pressure(_, _, _, _), do: :ok
end
