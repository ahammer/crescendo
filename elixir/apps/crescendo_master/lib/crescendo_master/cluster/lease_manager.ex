defmodule CrescendoMaster.Cluster.LeaseManager do
  @moduledoc """
  Owns active workstream execution leases across local and remote worker nodes.

  - Dispatches workstreams either to Master's embedded local `CrescendoWorker.Executor`
    or over the mTLS WebSocket to a remote macOS/Windows worker.
  - Handles transient node disconnects with a configurable `lease_grace_ms` (default 60s):
    if the worker reconnects within grace and reports the lease in `node.hello`, execution
    resumes transparently; otherwise the lease is cleanly orphaned and the owner receives
    `{:lease_disconnected, lease_id, node_id}` without burning a model failure attempt.
  - Stores uploaded artifacts under `<state_root>/artifacts/<lease_id>/`.
  """

  use GenServer
  require Logger

  alias CrescendoCore.DiskStats
  alias CrescendoMaster.Board
  alias CrescendoMaster.Cluster.NodeRegistry
  alias CrescendoWorker.Executor

  @default_grace_ms 60_000
  @default_artifact_ttl_hours 48

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Dispatches a task map to `node_id`, returning `{:ok, lease_id}` and forwarding lifecycle messages to `owner_pid`."
  @spec dispatch(String.t(), map(), pid(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def dispatch(node_id, task, owner_pid, opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, {:dispatch, node_id, task, owner_pid, opts})
  end

  @doc "Cancels an active lease on its assigned node."
  @spec cancel(String.t(), String.t(), GenServer.server()) :: :ok
  def cancel(lease_id, reason \\ "operator", server \\ __MODULE__) do
    GenServer.cast(server, {:cancel, lease_id, reason})
  end

  @doc "Handles an incoming task frame (`task.ack`, `task.phase`, `task.event`, `task.turn_result`) from a worker."
  @spec handle_worker_frame(String.t(), String.t(), map(), GenServer.server()) :: :ok
  def handle_worker_frame(node_id, type, payload, server \\ __MODULE__) do
    GenServer.cast(server, {:worker_frame, node_id, type, payload})
  end

  @doc "Called when a remote node disconnects; starts the reconnect grace timer for its active leases."
  @spec node_disconnected(String.t(), GenServer.server()) :: :ok
  def node_disconnected(node_id, server \\ __MODULE__), do: GenServer.cast(server, {:node_disconnected, node_id})

  @doc "Reconciles a reconnecting node's `active_leases`, returning `{accepted, to_cancel}`."
  @spec reconcile_node(String.t(), [String.t()], GenServer.server()) :: {[String.t()], [String.t()]}
  def reconcile_node(node_id, reported_leases, server \\ __MODULE__) do
    GenServer.call(server, {:reconcile_node, node_id, reported_leases})
  end

  @doc "Stores an artifact uploaded for an active lease."
  @spec store_artifact(String.t(), String.t(), binary(), GenServer.server()) :: {:ok, Path.t()} | {:error, term()}
  def store_artifact(lease_id, name, bytes, server \\ __MODULE__) do
    store_artifact_with_meta(lease_id, name, bytes, %{}, server)
  end

  @doc "Stores an artifact with optional metadata (`rel_path`, `captured_at`) and persists image artifacts for 48h."
  @spec store_artifact_with_meta(String.t(), String.t(), binary(), map(), GenServer.server()) ::
          {:ok, Path.t()} | {:error, term()}
  def store_artifact_with_meta(lease_id, name, bytes, meta, server \\ __MODULE__) do
    GenServer.call(server, {:store_artifact, lease_id, name, bytes, meta || %{}})
  end

  @doc "Lists all currently tracked leases."
  @spec list_leases(GenServer.server()) :: [map()]
  def list_leases(server \\ __MODULE__), do: GenServer.call(server, :list_leases)

  @impl true
  def init(opts) do
    {:ok, task_sup} = Task.Supervisor.start_link()

    {:ok,
     %{
       registry: Keyword.get(opts, :registry, NodeRegistry),
       artifacts_root: Keyword.get(opts, :artifacts_root, Path.join(System.tmp_dir!(), "crescendo_artifacts")),
       lease_grace_ms: Keyword.get(opts, :lease_grace_ms, @default_grace_ms),
       task_sup: task_sup,
       leases: %{}
     }}
  end

  @impl true
  def handle_call({:dispatch, node_id, task, owner_pid, opts}, _from, state) do
    lease_id = task["lease_id"] || "lease_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    required_locks = Keyword.get(opts, :locks, [])

    case NodeRegistry.reserve_slot(node_id, lease_id, required_locks, state.registry) do
      {:ok, node} ->
        task_with_id = Map.put(task, "lease_id", lease_id)
        local_pid = start_execution(node, task_with_id, state)

        lease = %{
          lease_id: lease_id,
          node_id: node_id,
          node_os: node.os,
          owner_pid: owner_pid,
          local_pid: local_pid,
          status: :running,
          phase: "assigned",
          grace_timer: nil,
          artifacts: [],
          artifact_hashes: MapSet.new(),
          project_id: task["project_id"],
          work_item_key: task["work_item_key"] || task["work_item"],
          work_item_id: task["work_item_id"],
          run_id: task["run_id"],
          run_uid: task["run_uid"],
          source_kind: task["source_kind"] || "lease",
          started_at: DateTime.utc_now()
        }

        {:reply, {:ok, lease_id}, put_in(state.leases[lease_id], lease)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:reconcile_node, node_id, reported_leases}, _from, state) do
    reported = MapSet.new(reported_leases)

    {accepted, next_leases} =
      Enum.reduce(state.leases, {[], state.leases}, fn
        {lid, %{node_id: ^node_id} = lease}, {acc, map} ->
          if MapSet.member?(reported, lid) do
            if lease.grace_timer, do: Process.cancel_timer(lease.grace_timer)
            updated = %{lease | status: :running, grace_timer: nil}
            {[lid | acc], Map.put(map, lid, updated)}
          else
            {acc, map}
          end

        _, acc ->
          acc
      end)

    accepted_set = MapSet.new(accepted)
    to_cancel = reported_leases |> Enum.reject(&MapSet.member?(accepted_set, &1))
    {:reply, {accepted, to_cancel}, %{state | leases: next_leases}}
  end

  def handle_call({:store_artifact, lease_id, name, bytes, meta}, _from, state) do
    case Map.get(state.leases, lease_id) do
      nil ->
        {:reply, {:error, :unknown_lease}, state}

      lease ->
        persist_lease_artifact(lease_id, lease, name, bytes, meta, state)
    end
  end

  def handle_call(:list_leases, _from, state) do
    {:reply, Map.values(state.leases), state}
  end

  @impl true
  def handle_cast({:cancel, lease_id, reason}, state) do
    case Map.pop(state.leases, lease_id) do
      {nil, _} ->
        {:noreply, state}

      {lease, rest} ->
        if lease.grace_timer, do: Process.cancel_timer(lease.grace_timer)
        if is_pid(lease.local_pid), do: Task.Supervisor.terminate_child(state.task_sup, lease.local_pid)

        case NodeRegistry.get_node(lease.node_id, state.registry) do
          %{socket_pid: pid} when is_pid(pid) ->
            send(pid, {:cluster_send, "task.cancel", %{"lease_id" => lease_id, "reason" => reason}})

          _ ->
            :ok
        end

        NodeRegistry.release_slot(lease.node_id, lease_id, state.registry)
        {:noreply, %{state | leases: rest}}
    end
  end

  def handle_cast({:worker_frame, _node_id, type, %{"lease_id" => lease_id} = payload}, state) do
    case Map.get(state.leases, lease_id) do
      nil ->
        {:noreply, state}

      lease ->
        send(lease.owner_pid, {:lease_update, lease_id, type, payload})

        case type do
          "task.phase" ->
            {:noreply, put_in(state.leases[lease_id].phase, payload["phase"] || lease.phase)}

          "task.turn_result" ->
            if lease.grace_timer, do: Process.cancel_timer(lease.grace_timer)
            NodeRegistry.release_slot(lease.node_id, lease_id, state.registry)
            {:noreply, %{state | leases: Map.delete(state.leases, lease_id)}}

          _ ->
            {:noreply, state}
        end
    end
  end

  def handle_cast({:worker_frame, _node_id, _type, _payload}, state), do: {:noreply, state}

  def handle_cast({:node_disconnected, node_id}, state) do
    next_leases =
      Map.new(state.leases, fn
        {lid, %{node_id: ^node_id, status: :running} = lease} ->
          timer = Process.send_after(self(), {:grace_expired, lid}, state.lease_grace_ms)
          {lid, %{lease | status: :disconnected, grace_timer: timer}}

        other ->
          other
      end)

    {:noreply, %{state | leases: next_leases}}
  end

  @impl true
  def handle_info({:grace_expired, lease_id}, state) do
    case Map.pop(state.leases, lease_id) do
      {%{status: :disconnected} = lease, rest} ->
        Logger.warning("Lease #{lease_id} orphaned after node #{lease.node_id} exceeded grace window")
        NodeRegistry.release_slot(lease.node_id, lease_id, state.registry)
        send(lease.owner_pid, {:lease_disconnected, lease_id, lease.node_id})
        {:noreply, %{state | leases: rest}}

      _ ->
        {:noreply, state}
    end
  end

  defp start_execution(%{transport: :local} = node, task, state) do
    mgr = self()
    ws_root = node.workspace_root || Path.join(System.tmp_dir!(), "crescendo_local_ws")
    lease_id = task["lease_id"]

    on_artifact = fn entry ->
      meta = %{
        "rel_path" => entry.rel_path,
        "captured_at" => entry.captured_at
      }

      _ = store_artifact_with_meta(lease_id, entry.filename, entry.bytes, meta, mgr)
      :ok
    end

    {:ok, pid} =
      Task.Supervisor.start_child(state.task_sup, fn ->
        emit = fn type, payload -> GenServer.cast(mgr, {:worker_frame, node.node_id, type, payload}) end
        Executor.run_task(task, ws_root, emit, providers: node.providers_cfg, on_artifact: on_artifact)
      end)

    pid
  end

  defp start_execution(%{transport: :websocket, socket_pid: pid}, task, _state) when is_pid(pid) do
    send(pid, {:cluster_send, "task.assign", task})
    nil
  end

  defp persist_lease_artifact(lease_id, lease, name, bytes, meta, state) do
    safe_name = name |> Path.basename() |> String.replace(~r/[^A-Za-z0-9._-]+/, "_")
    sha256 = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    if MapSet.member?(lease.artifact_hashes, sha256) do
      {:reply, {:ok, Path.join([state.artifacts_root, lease_id, safe_name])}, state}
    else
      write_and_index_artifact(lease_id, lease, safe_name, bytes, sha256, meta, state)
    end
  end

  defp write_and_index_artifact(lease_id, lease, safe_name, bytes, sha256, meta, state) do
    uid = "art_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    dir = Path.join(state.artifacts_root, lease_id)

    case DiskStats.image_content_type(safe_name, bytes) do
      {:ok, content_type} ->
        storage_rel = Path.join(lease_id, "#{uid}_#{safe_name}")
        dest = Path.join(state.artifacts_root, storage_rel)

        with :ok <- File.mkdir_p(dir),
             :ok <- File.write(dest, bytes) do
          record_image_artifact(uid, lease, safe_name, storage_rel, content_type, byte_size(bytes), sha256, meta)

          updated = %{
            lease
            | artifacts: Enum.uniq([safe_name | lease.artifacts]),
              artifact_hashes: MapSet.put(lease.artifact_hashes, sha256)
          }

          {:reply, {:ok, dest}, put_in(state.leases[lease_id], updated)}
        else
          {:error, reason} -> {:reply, {:error, reason}, state}
        end

      :error ->
        dest = Path.join(dir, safe_name)

        with :ok <- File.mkdir_p(dir),
             :ok <- File.write(dest, bytes) do
          updated = %{
            lease
            | artifacts: Enum.uniq([safe_name | lease.artifacts]),
              artifact_hashes: MapSet.put(lease.artifact_hashes, sha256)
          }

          {:reply, {:ok, dest}, put_in(state.leases[lease_id], updated)}
        else
          {:error, reason} -> {:reply, {:error, reason}, state}
        end
    end
  end

  defp record_image_artifact(uid, lease, filename, storage_rel, content_type, byte_size, sha256, meta) do
    now = DateTime.utc_now()
    captured_at = parse_captured_at(meta["captured_at"] || meta[:captured_at], now)
    ttl_hours = configured_retention_hours()
    expires_at = DateTime.add(captured_at, ttl_hours * 3600, :second)
    {work_item_id, project_id} = resolve_artifact_owner(lease)

    attrs = %{
      uid: uid,
      project_id: project_id,
      work_item_id: work_item_id,
      run_id: lease.run_id,
      lease_id: lease.lease_id,
      node_id: lease.node_id,
      node_os: lease.node_os || "linux",
      source_kind: lease.source_kind || "lease",
      filename: filename,
      rel_path: to_string(meta["rel_path"] || meta[:rel_path] || filename),
      content_type: content_type,
      byte_size: byte_size,
      storage_path: storage_rel,
      sha256: sha256,
      captured_at: captured_at,
      expires_at: expires_at
    }

    if Process.whereis(CrescendoMaster.Repo) do
      case Board.record_artifact(attrs) do
        {:ok, art} -> broadcast_artifact_captured(art.uid)
        {:error, _} -> :ok
      end
    end
  rescue
    _ -> :ok
  end

  defp resolve_artifact_owner(lease) do
    cond do
      is_integer(lease.work_item_id) ->
        {lease.work_item_id, lease.project_id}

      is_binary(lease.work_item_key) and Process.whereis(CrescendoMaster.Repo) != nil ->
        case Board.get_work_item(lease.work_item_key) do
          %{id: wid, project_id: pid} -> {wid, lease.project_id || pid}
          nil -> {nil, lease.project_id}
        end

      true ->
        {nil, lease.project_id}
    end
  end

  defp parse_captured_at(iso, fallback) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> fallback
    end
  end

  defp parse_captured_at(_, fallback), do: fallback

  defp configured_retention_hours do
    case Application.get_env(:crescendo_master, :service_config) do
      %{hygiene: %{retention_hours: h}} when is_integer(h) and h > 0 -> h
      _ -> @default_artifact_ttl_hours
    end
  end

  defp broadcast_artifact_captured(uid) do
    if Process.whereis(CrescendoMaster.PubSub) do
      Phoenix.PubSub.broadcast(CrescendoMaster.PubSub, "crescendo:updates", {:artifact_captured, uid})
    end
  end
end
