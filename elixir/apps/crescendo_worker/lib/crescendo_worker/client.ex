defmodule CrescendoWorker.Client do
  @moduledoc """
  Outbound mTLS WebSocket worker daemon client (built on `Mint.HTTP` + `Mint.WebSocket`).

  Connects to Linux Master (`wss://<master>:4281/cluster/ws`), advertises node capabilities
  and installed providers via `node.hello` / `node.heartbeat`, spawns concurrent `Executor`
  tasks up to `config.slots`, buffers events across transient disconnects, and automatically
  reconnects with jittered backoff.
  """

  use GenServer
  require Logger

  alias CrescendoCore.Cluster.{Protocol, TLS}
  alias CrescendoCore.Workspace
  alias CrescendoWorker.{ArtifactHarvester, Executor, HealthProbe}

  @heartbeat_ms 15_000
  @max_buffer 200

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name)
    if name, do: GenServer.start_link(__MODULE__, opts, name: name), else: GenServer.start_link(__MODULE__, opts)
  end

  @doc "Returns current worker client status (`:connected | :connecting`, active leases, draining)."
  @spec status(GenServer.server()) :: map()
  def status(server), do: GenServer.call(server, :status)

  @impl true
  def init(opts) do
    config = Keyword.fetch!(opts, :config)
    {:ok, task_sup} = Task.Supervisor.start_link()

    state = %{
      config: config,
      task_sup: task_sup,
      conn: nil,
      websocket: nil,
      request_ref: nil,
      upgrade_status: nil,
      upgrade_headers: [],
      status: :connecting,
      draining: false,
      active_leases: %{},
      outbound_buffer: :queue.new(),
      buffer_len: 0,
      backoff_ms: 1_000,
      heartbeat_ms: Keyword.get(opts, :heartbeat_ms, @heartbeat_ms),
      verify_hostname: Keyword.get(opts, :verify_hostname, false),
      probe: HealthProbe.probe(config.providers, workspace_root: config.workspace_root)
    }

    send(self(), :connect)
    {:ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       node_id: state.config.node_id,
       status: state.status,
       draining: state.draining,
       active_leases: Map.keys(state.active_leases),
       slots: state.config.slots,
       free_slots: max(state.config.slots - map_size(state.active_leases), 0)
     }, state}
  end

  @impl true
  def handle_info(:connect, state) do
    case connect_ws(state.config, state.verify_hostname) do
      {:ok, conn, ref} ->
        {:noreply, %{state | conn: conn, request_ref: ref, status: :upgrading}}

      {:error, reason} ->
        Logger.warning("Worker #{state.config.node_id} connect failed: #{inspect(reason)}; retrying in #{state.backoff_ms}ms")
        schedule_reconnect(state)
    end
  end

  def handle_info(:heartbeat, %{status: :connected} = state) do
    probe = HealthProbe.probe(state.config.providers, workspace_root: state.config.workspace_root)
    state = %{state | probe: probe}
    state = send_frame(state, "node.heartbeat", heartbeat_payload(state))
    Process.send_after(self(), :heartbeat, state.heartbeat_ms)
    {:noreply, state}
  end

  def handle_info(:heartbeat, state), do: {:noreply, state}

  def handle_info({:emit_frame, type, payload}, state) do
    {:noreply, send_or_buffer(state, type, payload)}
  end

  def handle_info({:lease_finished, lease_id}, state) do
    {:noreply, %{state | active_leases: Map.delete(state.active_leases, lease_id)}}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    next_leases =
      state.active_leases
      |> Enum.reject(fn {_id, info} -> info.pid == pid end)
      |> Map.new()

    {:noreply, %{state | active_leases: next_leases}}
  end

  def handle_info(message, %{conn: conn} = state) when conn != nil do
    case Mint.WebSocket.stream(conn, message) do
      :unknown ->
        {:noreply, state}

      {:ok, conn, responses} ->
        state = %{state | conn: conn}
        {:noreply, handle_mint_responses(state, responses)}

      {:error, conn, reason, _responses} ->
        Logger.warning("Worker #{state.config.node_id} socket error: #{inspect(reason)}")
        _ = Mint.HTTP.close(conn)
        schedule_reconnect(%{state | conn: nil, websocket: nil, request_ref: nil, status: :disconnected})
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp connect_ws(config, verify_hostname) do
    uri = URI.parse(config.master_url)
    scheme = if uri.scheme in ["wss", "https"], do: :https, else: :http
    ws_scheme = if scheme == :https, do: :wss, else: :ws
    port = uri.port || if(scheme == :https, do: 443, else: 80)
    path = uri.path || "/cluster/ws"

    transport_opts =
      if scheme == :https do
        TLS.client_ssl_opts(config.tls, verify_hostname: verify_hostname)
      else
        []
      end

    with {:ok, conn} <- Mint.HTTP.connect(scheme, uri.host, port, protocols: [:http1], transport_opts: transport_opts),
         {:ok, conn, ref} <- Mint.WebSocket.upgrade(ws_scheme, conn, path, []) do
      {:ok, conn, ref}
    end
  end

  defp handle_mint_responses(state, responses) do
    Enum.reduce(responses, state, fn resp, acc -> handle_one_response(acc, resp) end)
  end

  defp handle_one_response(%{request_ref: ref} = state, {:status, ref, status}) do
    %{state | upgrade_status: status}
  end

  defp handle_one_response(%{request_ref: ref} = state, {:headers, ref, headers}) do
    %{state | upgrade_headers: headers}
  end

  defp handle_one_response(%{request_ref: ref, status: :upgrading} = state, {:done, ref}) do
    case open_websocket(state.conn, ref, state.upgrade_status || 101, state.upgrade_headers) do
      {:ok, conn, websocket} ->
        state = %{state | conn: conn, websocket: websocket, status: :connected, backoff_ms: 1_000}
        state = send_frame(state, "node.hello", hello_payload(state))
        state = flush_buffer(state)
        Process.send_after(self(), :heartbeat, state.heartbeat_ms)
        state

      {:error, _conn, reason} ->
        Logger.warning("Worker #{state.config.node_id} WS upgrade failed: #{inspect(reason)}")
        %{state | status: :disconnected}
    end
  end

  defp handle_one_response(%{request_ref: ref, websocket: ws} = state, {:data, ref, data}) when ws != nil do
    case Mint.WebSocket.decode(ws, data) do
      {:ok, ws, frames} ->
        state = %{state | websocket: ws}
        Enum.reduce(frames, state, &handle_ws_frame(&2, &1))

      {:error, ws, _reason} ->
        %{state | websocket: ws}
    end
  end

  defp handle_one_response(state, _), do: state

  # Works around mint_web_socket 1.0.6's `@opaque t` declaring `fragment: tuple()` with default `nil`.
  defp open_websocket(conn, ref, status, headers) do
    apply(Mint.WebSocket, :new, [conn, ref, status, headers])
  end

  defp handle_ws_frame(state, {:text, json}) do
    case Protocol.decode(json) do
      {:ok, frame} -> handle_protocol_frame(state, frame)
      _ -> state
    end
  end

  defp handle_ws_frame(state, {:ping, data}), do: send_raw_ws(state, {:pong, data})

  defp handle_ws_frame(state, {:close, _code, _reason}) do
    if state.conn, do: Mint.HTTP.close(state.conn)
    Process.send_after(self(), :connect, state.backoff_ms)
    %{state | conn: nil, websocket: nil, request_ref: nil, status: :disconnected}
  end

  defp handle_ws_frame(state, _), do: state

  defp handle_protocol_frame(state, %{type: "node.welcome", payload: payload}) do
    cancel_ids = Map.get(payload, "cancel_leases", [])
    Enum.reduce(cancel_ids, state, &cancel_lease(&2, &1))
  end

  defp handle_protocol_frame(state, %{type: "node.drain"}), do: %{state | draining: true}
  defp handle_protocol_frame(state, %{type: "node.undrain"}), do: %{state | draining: false}

  defp handle_protocol_frame(state, %{type: "task.cancel", payload: %{"lease_id" => lease_id}}) do
    cancel_lease(state, lease_id)
  end

  defp handle_protocol_frame(state, %{type: "task.assign", payload: %{"lease_id" => lease_id} = task}) do
    parent = self()
    config = state.config
    verify_hostname = state.verify_hostname
    ws_key = Workspace.safe_key(task["workspace_key"] || task["work_item"] || lease_id)

    ssl_opts =
      if String.starts_with?(config.artifact_base_url, "https://") do
        TLS.client_ssl_opts(config.tls, verify_hostname: verify_hostname)
      else
        []
      end

    on_artifact = fn entry ->
      _ = ArtifactHarvester.upload_remote(config.artifact_base_url, lease_id, entry, ssl_opts)
      :ok
    end

    {:ok, pid} =
      Task.Supervisor.start_child(state.task_sup, fn ->
        emit = fn type, payload -> send(parent, {:emit_frame, type, payload}) end

        try do
          Executor.run_task(task, config.workspace_root, emit,
            providers: config.providers,
            on_artifact: on_artifact
          )
        after
          send(parent, {:lease_finished, lease_id})
        end
      end)

    Process.monitor(pid)
    put_in(state.active_leases[lease_id], %{pid: pid, workspace_key: ws_key, started_at: DateTime.utc_now()})
  end

  defp handle_protocol_frame(state, %{type: "workspace.remove", payload: payload}) do
    keys =
      List.wrap(payload["workspace_keys"] || []) ++
        if(is_binary(payload["workspace_key"]), do: [payload["workspace_key"]], else: [])

    active_ws_keys = active_workspace_keys(state)
    ws_root = state.config.workspace_root

    {:ok, _} =
      Task.Supervisor.start_child(state.task_sup, fn ->
        remove_worker_workspaces(ws_root, keys, active_ws_keys)
      end)

    state
  end

  defp handle_protocol_frame(state, %{type: "hygiene.sweep", payload: payload}) do
    active_ws_keys = active_workspace_keys(state)
    keep = payload |> Map.get("keep_keys", []) |> List.wrap() |> Enum.map(&Workspace.safe_key(to_string(&1))) |> MapSet.new()
    remove_set = payload |> Map.get("remove_keys", []) |> List.wrap() |> Enum.map(&Workspace.safe_key(to_string(&1))) |> MapSet.new()
    max_age_hours = payload["max_age_hours"] || 48
    cutoff = System.os_time(:second) - round(max_age_hours * 3600)
    ws_root = state.config.workspace_root

    {:ok, _} =
      Task.Supervisor.start_child(state.task_sup, fn ->
        sweep_worker_workspaces(ws_root, active_ws_keys, keep, remove_set, cutoff)
      end)

    state
  end

  defp handle_protocol_frame(state, _), do: state

  defp cancel_lease(state, lease_id) do
    case Map.pop(state.active_leases, lease_id) do
      {%{pid: pid}, rest} ->
        _ = Task.Supervisor.terminate_child(state.task_sup, pid)
        %{state | active_leases: rest}

      {nil, _} ->
        state
    end
  end

  defp hello_payload(state) do
    %{
      "node_id" => state.config.node_id,
      "os" => state.probe["os"],
      "arch" => state.probe["arch"],
      "hostname" => state.probe["hostname"],
      "slots" => state.config.slots,
      "free_slots" => max(state.config.slots - map_size(state.active_leases), 0),
      "priority" => state.config.priority,
      "capabilities" => state.config.capabilities,
      "locks" => state.config.locks,
      "providers" => state.probe["providers"],
      "disk" => state.probe["disk"],
      "active_leases" => Map.keys(state.active_leases),
      "draining" => state.draining
    }
  end

  defp heartbeat_payload(state) do
    %{
      "node_id" => state.config.node_id,
      "status" => if(state.draining, do: "draining", else: "online"),
      "slots" => state.config.slots,
      "free_slots" => max(state.config.slots - map_size(state.active_leases), 0),
      "active_leases" => Map.keys(state.active_leases),
      "providers" => state.probe["providers"],
      "disk" => state.probe["disk"]
    }
  end

  defp active_workspace_keys(state) do
    state.active_leases
    |> Map.values()
    |> Enum.map(&Map.get(&1, :workspace_key))
    |> Enum.filter(&is_binary/1)
    |> MapSet.new()
  end

  defp remove_worker_workspaces(ws_root, keys, active_ws_keys) do
    Enum.each(keys, fn raw_key ->
      safe = Workspace.safe_key(to_string(raw_key))
      target = Path.join(ws_root, safe)

      if not MapSet.member?(active_ws_keys, safe) and
           not String.ends_with?(safe, "_report_card") and
           File.dir?(target) do
        _ = Workspace.remove(ws_root, target)
      end
    end)
  end

  defp sweep_worker_workspaces(ws_root, active_ws_keys, keep, remove_set, cutoff) do
    case File.ls(ws_root) do
      {:ok, names} ->
        Enum.each(names, fn name ->
          maybe_remove_worker_workspace(ws_root, name, active_ws_keys, keep, remove_set, cutoff)
        end)

      {:error, _} ->
        :ok
    end
  end

  defp maybe_remove_worker_workspace(ws_root, name, active_ws_keys, keep, remove_set, cutoff) do
    protected? =
      MapSet.member?(active_ws_keys, name) or
        MapSet.member?(keep, name) or
        String.ends_with?(name, "_report_card")

    if not protected? do
      full = Path.join(ws_root, name)

      stale? =
        case File.lstat(full, time: :posix) do
          {:ok, %File.Stat{type: :directory, mtime: mtime}} ->
            MapSet.member?(remove_set, name) or mtime < cutoff

          _ ->
            false
        end

      if stale?, do: _ = Workspace.remove(ws_root, full)
    end
  end

  defp send_or_buffer(%{status: :connected} = state, type, payload), do: send_frame(state, type, payload)

  defp send_or_buffer(state, type, payload) do
    q = :queue.in({type, payload}, state.outbound_buffer)

    if state.buffer_len >= @max_buffer do
      {{:value, _dropped}, q2} = :queue.out(q)
      %{state | outbound_buffer: q2}
    else
      %{state | outbound_buffer: q, buffer_len: state.buffer_len + 1}
    end
  end

  defp flush_buffer(state) do
    items = :queue.to_list(state.outbound_buffer)
    next = %{state | outbound_buffer: :queue.new(), buffer_len: 0}
    Enum.reduce(items, next, fn {type, payload}, acc -> send_frame(acc, type, payload) end)
  end

  defp send_frame(state, type, payload) do
    json = Protocol.encode!(type, payload)
    send_raw_ws(state, {:text, json})
  end

  defp send_raw_ws(%{conn: conn, websocket: ws, request_ref: ref} = state, frame) when conn != nil and ws != nil do
    with {:ok, ws, data} <- Mint.WebSocket.encode(ws, frame),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(conn, ref, data) do
      %{state | conn: conn, websocket: ws}
    else
      _ -> state
    end
  end

  defp send_raw_ws(state, _frame), do: state

  defp schedule_reconnect(state) do
    delay = min(state.backoff_ms, 30_000)
    Process.send_after(self(), :connect, delay)
    {:noreply, %{state | backoff_ms: min(delay * 2, 30_000)}}
  end
end
