defmodule CrescendoMaster.DiskHygiene do
  @moduledoc """
  Automated disk-space hygiene, 48h artifact/evidence/sample retention, idle Cargo slot
  pruning, and soft/hard disk watermark circuit-breaker across Master and remote workers.
  """

  use GenServer
  require Logger

  alias CrescendoCore.{DiskStats, Workspace}
  alias CrescendoMaster.{Board, Config, Governor, Orchestrator, QuotaProbe}
  alias CrescendoMaster.Cluster.NodeRegistry

  @bytes_per_gb 1_073_741_824
  @bytes_per_mb 1_048_576

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Returns the latest disk hygiene snapshot, directory breakdown, and watermark state."
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__) do
    GenServer.call(server, :status)
  catch
    :exit, _ -> default_status()
  end

  @doc "Runs an immediate hygiene sweep (`mode: :normal | :aggressive | :cycle`) and returns stats."
  @spec run_sweep(keyword(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def run_sweep(opts \\ [], server \\ __MODULE__) do
    GenServer.call(server, {:run_sweep, opts}, 60_000)
  catch
    :exit, reason -> {:error, {:disk_hygiene_unavailable, reason}}
  end

  @doc "Reclaims local and remote workspaces for a terminal (`done`/`retired`) work item asynchronously."
  @spec reclaim_work_item_workspaces(map(), GenServer.server()) :: :ok
  def reclaim_work_item_workspaces(item, server \\ __MODULE__)

  def reclaim_work_item_workspaces(%{project_id: project_id, key: key}, server)
      when is_binary(project_id) and is_binary(key) do
    if server_alive?(server) do
      GenServer.cast(server, {:reclaim_work_item, project_id, key})
    end

    :ok
  end

  def reclaim_work_item_workspaces(_, _server), do: :ok

  @doc "Triggers a cycle-boundary hygiene sweep once a project's slots have drained."
  @spec run_cycle_hygiene(String.t(), GenServer.server()) :: :ok
  def run_cycle_hygiene(project_id, server \\ __MODULE__) when is_binary(project_id) do
    if server_alive?(server) do
      GenServer.cast(server, {:cycle_hygiene, project_id})
    end

    :ok
  end

  @doc "Classifies disk pressure (`:ok | :soft | :hard`) with recovery hysteresis."
  @spec classify_pressure(map() | nil, map(), :ok | :soft | :hard) :: :ok | :soft | :hard
  def classify_pressure(nil, _cfg, _prev), do: :ok

  def classify_pressure(%{free_bytes: free_bytes, used_percent: used_pct}, cfg, prev)
      when is_number(free_bytes) and is_number(used_pct) do
    free_gb = free_bytes / @bytes_per_gb

    cond do
      free_gb < cfg.hard_free_gb or used_pct >= cfg.hard_used_percent ->
        :hard

      prev == :hard and (free_gb < cfg.hard_free_gb + 5.0 or used_pct > cfg.hard_used_percent - 2.0) ->
        :hard

      free_gb < cfg.soft_free_gb or used_pct >= cfg.soft_used_percent ->
        :soft

      true ->
        :ok
    end
  end

  def classify_pressure(_, _cfg, _prev), do: :ok

  @impl true
  def init(opts) do
    {:ok, bg_sup} = Task.Supervisor.start_link()
    resolved = resolve_init_config(opts)

    state = %{
      bg_sup: bg_sup,
      state_root: resolved.state_root,
      workspace_root: resolved.workspace_root,
      hygiene: resolved.hygiene,
      local_node_id: resolved.local_node_id,
      registry: Keyword.get(opts, :registry, NodeRegistry),
      governor: Keyword.get(opts, :governor, Governor),
      orchestrator: Keyword.get(opts, :orchestrator, Orchestrator),
      quota_probe: Keyword.get(opts, :quota_probe, QuotaProbe),
      disk_stat_fun: Keyword.get(opts, :disk_stat_fun, &DiskStats.stat_path/1),
      now_fun: Keyword.get(opts, :now_fun, &DateTime.utc_now/0),
      auto_tick: Keyword.get(opts, :auto_tick, true),
      master_disk: nil,
      pressure: :ok,
      directory_sizes: %{},
      last_sweep_at: nil,
      last_sweep_stats: %{},
      reclaimed_history: []
    }

    if state.auto_tick and state.hygiene.enabled do
      Process.send_after(self(), :tick, 3_000)
    end

    {:ok, state}
  end

  defp resolve_init_config(opts) do
    cfg = Keyword.get(opts, :config)
    state_root = Keyword.get(opts, :state_root) || cfg_get(cfg, [:state_root]) || System.tmp_dir!()

    workspace_root =
      Keyword.get(opts, :workspace_root) ||
        cfg_get(cfg, [:cluster, :local_worker, :workspace_root]) ||
        Path.join(state_root, "workspaces")

    hygiene_override = Keyword.get(opts, :hygiene) || cfg_get(cfg, [:hygiene]) || %{}
    local_node_id = Keyword.get(opts, :local_node_id) || cfg_get(cfg, [:cluster, :local_worker, :node_id]) || "linux-main"

    %{
      state_root: Path.expand(state_root),
      workspace_root: Path.expand(workspace_root),
      hygiene: Map.merge(Config.default_hygiene(), hygiene_override),
      local_node_id: local_node_id
    }
  end

  defp cfg_get(cfg, path) when is_map(cfg), do: get_in(cfg, path)
  defp cfg_get(_, _), do: nil

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, build_status(state), state}
  end

  def handle_call({:run_sweep, opts}, _from, state) do
    mode = parse_mode(Keyword.get(opts, :mode, :normal))
    {next_state, stats} = execute_cycle(state, mode, opts)
    {:reply, {:ok, stats}, next_state}
  end

  @impl true
  def handle_cast({:reclaim_work_item, project_id, key}, state) do
    keys = work_item_workspace_keys(project_id, key)
    active_ws = active_workspace_keys(state)
    ws_root = state.workspace_root
    registry = state.registry

    {:ok, _} =
      Task.Supervisor.start_child(state.bg_sup, fn ->
        remove_local_workspaces(ws_root, keys, active_ws)
        safe_broadcast_frame(registry, "workspace.remove", %{"workspace_keys" => keys})
      end)

    {:noreply, state}
  end

  def handle_cast({:cycle_hygiene, _project_id}, state) do
    {next_state, _stats} = execute_cycle(state, :cycle, [])
    {:noreply, next_state}
  end

  defp remove_local_workspaces(ws_root, keys, active_ws) do
    Enum.each(keys, fn k ->
      safe = Workspace.safe_key(k)
      target = Path.join(ws_root, safe)

      if not MapSet.member?(active_ws, safe) and File.dir?(target) do
        _ = Workspace.remove(ws_root, target)
      end
    end)
  end

  @impl true
  def handle_info(:tick, state) do
    {next_state, _stats} = execute_cycle(state, :normal, [])
    if next_state.auto_tick, do: Process.send_after(self(), :tick, next_state.hygiene.check_interval_ms)
    {:noreply, next_state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # --- Main Hygiene Execution ---

  defp execute_cycle(state, requested_mode, opts) do
    now = Keyword.get(opts, :now) || state.now_fun.()
    master_disk = measure_disk(state.disk_stat_fun, state.state_root)
    pressure = classify_pressure(master_disk, state.hygiene, state.pressure)
    update_local_node_disk(state, master_disk, pressure)
    sync_governor_disk_pause(state, master_disk, pressure)

    effective_mode =
      if pressure in [:soft, :hard] and requested_mode == :normal do
        :aggressive
      else
        requested_mode
      end

    stats = run_cleanup_stages(state, effective_mode, now)

    # Re-measure disk after cleanup to allow immediate recovery if pressure dropped
    post_disk = measure_disk(state.disk_stat_fun, state.state_root)
    post_pressure = classify_pressure(post_disk, state.hygiene, pressure)
    update_local_node_disk(state, post_disk, post_pressure)
    sync_governor_disk_pause(state, post_disk, post_pressure)

    dir_sizes = measure_directory_sizes(state)
    record_telemetry_sample(state, post_disk, now)

    reclaimed_bytes = stats.bytes_reclaimed
    cutoff_24h = DateTime.add(now, -24 * 3600, :second)

    history =
      [{now, reclaimed_bytes} | state.reclaimed_history]
      |> Enum.filter(fn {ts, _} -> DateTime.compare(ts, cutoff_24h) != :lt end)

    next_state = %{
      state
      | master_disk: post_disk,
        pressure: post_pressure,
        directory_sizes: dir_sizes,
        last_sweep_at: now,
        last_sweep_stats: Map.put(stats, :mode, Atom.to_string(effective_mode)),
        reclaimed_history: history
    }

    broadcast_update(build_status(next_state))
    {next_state, Map.merge(stats, %{pressure: post_pressure, master_disk: post_disk})}
  end

  defp run_cleanup_stages(state, mode, now) do
    retention_hours = state.hygiene.retention_hours
    aggressive? = mode == :aggressive

    {ws_count, ws_bytes} = sweep_workspaces(state, retention_hours, now)
    {art_count, art_bytes} = prune_artifacts(state, retention_hours, aggressive?, now)
    {tr_count, tr_bytes} = prune_transcripts(state, retention_hours, aggressive?, now)
    {ev_dirs, ev_bins, ev_bytes} = prune_evidence(state, retention_hours, aggressive?, now)
    {cargo_slots, cargo_bytes} = prune_cargo_targets(state, mode)
    db_pruned = prune_db_samples(retention_hours, now)

    total_bytes = ws_bytes + art_bytes + tr_bytes + ev_bytes + cargo_bytes

    if total_bytes > 0 or ws_count > 0 or ev_bins > 0 or cargo_slots > 0 do
      Logger.info(
        "DiskHygiene sweep (#{mode}): reclaimed #{Float.round(total_bytes / @bytes_per_mb, 1)} MB " <>
          "(ws=#{ws_count}, artifacts=#{art_count}, transcripts=#{tr_count}, evidence_dirs=#{ev_dirs}, evidence_bins=#{ev_bins}, cargo_slots=#{cargo_slots})"
      )
    end

    %{
      workspaces_removed: ws_count,
      artifacts_removed: art_count,
      transcripts_removed: tr_count,
      evidence_dirs_removed: ev_dirs,
      evidence_binaries_stripped: ev_bins,
      cargo_slots_pruned: cargo_slots,
      db_rows_pruned: db_pruned,
      bytes_reclaimed: total_bytes
    }
  end

  # --- Stage 1: Workspaces (Local + Remote Workers) ---

  defp sweep_workspaces(state, retention_hours, now) do
    active_ws = active_workspace_keys(state)
    terminal_items = safe_terminal_work_items()

    terminal_ws_set =
      terminal_items
      |> Enum.flat_map(fn item -> work_item_workspace_keys(item.project_id, item.key) end)
      |> Enum.map(&Workspace.safe_key/1)
      |> MapSet.new()

    cutoff_unix = DateTime.to_unix(now, :second) - retention_hours * 3600

    {count, bytes} =
      case File.ls(state.workspace_root) do
        {:ok, names} ->
          Enum.reduce(names, {0, 0}, fn name, {c, b} ->
            sweep_one_workspace(state.workspace_root, name, active_ws, terminal_ws_set, cutoff_unix, {c, b})
          end)

        {:error, _} ->
          {0, 0}
      end

    safe_broadcast_frame(state.registry, "hygiene.sweep", %{
      "remove_keys" => MapSet.to_list(terminal_ws_set),
      "keep_keys" => MapSet.to_list(active_ws),
      "max_age_hours" => retention_hours
    })

    {count, bytes}
  end

  defp sweep_one_workspace(ws_root, name, active_ws, terminal_ws_set, cutoff_unix, {c, b}) do
    protected? = MapSet.member?(active_ws, name) or String.ends_with?(name, "_report_card")
    full = Path.join(ws_root, name)

    if protected? do
      {c, b}
    else
      case File.lstat(full, time: :posix) do
        {:ok, %File.Stat{type: :directory, mtime: mtime}} ->
          if MapSet.member?(terminal_ws_set, name) or mtime < cutoff_unix do
            size = DiskStats.dir_size_bytes(full, max_entries: 10_000)
            _ = Workspace.remove(ws_root, full)
            {c + 1, b + size}
          else
            {c, b}
          end

        _ ->
          {c, b}
      end
    end
  end

  # --- Stage 2: Artifacts (48h TTL + Byte Cap) ---

  defp prune_artifacts(state, retention_hours, aggressive?, now) do
    art_root = Path.join(state.state_root, "artifacts")
    max_bytes = state.hygiene.max_artifacts_mb * @bytes_per_mb

    expired_cutoff =
      if aggressive? do
        # Under soft/hard pressure, shorten retention to 12h (shift cutoff forward by retention - 12h)
        shift_hours = max(retention_hours - 12, 0)
        DateTime.add(now, shift_hours * 3600, :second)
      else
        now
      end

    paths =
      if Process.whereis(CrescendoMaster.Repo) do
        Board.delete_expired_artifacts(expired_cutoff) ++ Board.evict_artifacts_over_bytes(max_bytes)
      else
        []
      end

    {removed, bytes} =
      Enum.reduce(Enum.uniq(paths), {0, 0}, fn rel, {c, b} ->
        candidate = Path.join(art_root, rel)

        case Workspace.validate_within_root(art_root, candidate) do
          {:ok, valid} ->
            size = file_size_or_zero(valid)
            _ = File.rm(valid)
            {c + 1, b + size}

          _ ->
            {c, b}
        end
      end)

    # Also prune orphan files on disk older than retention_hours and empty lease subdirs
    {orphan_c, orphan_b} = sweep_orphan_artifact_files(art_root, DateTime.to_unix(now, :second) - retention_hours * 3600)
    {removed + orphan_c, bytes + orphan_b}
  end

  defp sweep_orphan_artifact_files(art_root, cutoff_unix) do
    case File.ls(art_root) do
      {:ok, subdirs} ->
        Enum.reduce(subdirs, {0, 0}, fn sub, acc ->
          sweep_artifact_subdir(Path.join(art_root, sub), cutoff_unix, acc)
        end)

      {:error, _} ->
        {0, 0}
    end
  end

  defp sweep_artifact_subdir(subdir, cutoff_unix, {c, b}) do
    case File.ls(subdir) do
      {:ok, []} ->
        _ = File.rmdir(subdir)
        {c, b}

      {:ok, files} ->
        {nc, nb} =
          Enum.reduce(files, {c, b}, fn file, {fc, fb} ->
            full = Path.join(subdir, file)

            case File.lstat(full, time: :posix) do
              {:ok, %File.Stat{type: :regular, mtime: mtime, size: size}} when mtime < cutoff_unix ->
                _ = File.rm(full)
                {fc + 1, fb + size}

              _ ->
                {fc, fb}
            end
          end)

        if File.ls(subdir) == {:ok, []}, do: _ = File.rmdir(subdir)
        {nc, nb}

      {:error, _} ->
        {c, b}
    end
  end

  # --- Stage 3: Transcripts (48h TTL) ---

  defp prune_transcripts(state, retention_hours, aggressive?, now) do
    tr_root = Path.join(state.state_root, "transcripts")
    active_paths = active_transcript_paths(state)
    hours = if aggressive?, do: min(retention_hours, 12), else: retention_hours
    cutoff_unix = DateTime.to_unix(now, :second) - hours * 3600

    case File.ls(tr_root) do
      {:ok, files} ->
        Enum.reduce(files, {0, 0}, fn file, {c, b} ->
          full = Path.join(tr_root, file)
          maybe_remove_transcript(full, active_paths, cutoff_unix, {c, b})
        end)

      {:error, _} ->
        {0, 0}
    end
  end

  defp maybe_remove_transcript(full, active_paths, cutoff_unix, {c, b}) do
    if MapSet.member?(active_paths, Path.expand(full)) do
      {c, b}
    else
      case File.lstat(full, time: :posix) do
        {:ok, %File.Stat{type: :regular, mtime: mtime, size: size}} when mtime < cutoff_unix ->
          _ = File.rm(full)
          {c + 1, b + size}

        _ ->
          {c, b}
      end
    end
  end

  # --- Stage 4: Evidence Pruning & Compiled Binary Stripping ---

  defp prune_evidence(state, retention_hours, aggressive?, now) do
    ev_root = Path.join(state.state_root, "evidence")
    hours = if aggressive?, do: min(retention_hours, 6), else: retention_hours
    cutoff_unix = DateTime.to_unix(now, :second) - hours * 3600
    min_bin_bytes = state.hygiene.strip_evidence_binaries_mb * @bytes_per_mb

    if File.dir?(ev_root) do
      {dirs_rm, dir_bytes} = prune_old_evidence_dirs(ev_root, cutoff_unix)
      {bins_rm, bin_bytes} = strip_evidence_binaries(ev_root, min_bin_bytes)
      {dirs_rm, bins_rm, dir_bytes + bin_bytes}
    else
      {0, 0, 0}
    end
  end

  defp prune_old_evidence_dirs(ev_root, cutoff_unix) do
    case File.ls(ev_root) do
      {:ok, projects} ->
        Enum.reduce(projects, {0, 0}, fn proj, acc ->
          prune_project_evidence(Path.join(ev_root, proj), ev_root, cutoff_unix, acc)
        end)

      {:error, _} ->
        {0, 0}
    end
  end

  defp prune_project_evidence(proj_dir, ev_root, cutoff_unix, acc) do
    case File.ls(proj_dir) do
      {:ok, entries} ->
        Enum.reduce(entries, acc, fn entry, inner ->
          full = Path.join(proj_dir, entry)

          if entry == "cycles" and File.dir?(full) do
            prune_subdirs_older_than(full, ev_root, cutoff_unix, inner)
          else
            maybe_prune_dir(full, ev_root, cutoff_unix, inner)
          end
        end)

      {:error, _} ->
        acc
    end
  end

  defp prune_subdirs_older_than(dir, root, cutoff_unix, acc) do
    case File.ls(dir) do
      {:ok, children} ->
        Enum.reduce(children, acc, fn child, inner ->
          maybe_prune_dir(Path.join(dir, child), root, cutoff_unix, inner)
        end)

      {:error, _} ->
        acc
    end
  end

  defp maybe_prune_dir(dir, root, cutoff_unix, {c, b}) do
    with {:ok, valid} <- Workspace.validate_within_root(root, dir),
         {:ok, %File.Stat{type: :directory, mtime: mtime}} <- File.lstat(valid, time: :posix),
         true <- mtime < cutoff_unix do
      size = DiskStats.dir_size_bytes(valid, max_entries: 15_000)
      _ = File.rm_rf(valid)
      {c + 1, b + size}
    else
      _ -> {c, b}
    end
  end

  defp strip_evidence_binaries(ev_root, min_bin_bytes) do
    walk_strip_binaries([ev_root], ev_root, min_bin_bytes, {0, 0}, 30_000)
  end

  defp walk_strip_binaries([], _root, _min_bytes, acc, _rem), do: acc
  defp walk_strip_binaries(_q, _root, _min_bytes, acc, rem) when rem <= 0, do: acc

  defp walk_strip_binaries([curr | rest], root, min_bytes, {c, b}, rem) do
    case File.lstat(curr) do
      {:ok, %File.Stat{type: :directory}} ->
        children =
          case File.ls(curr) do
            {:ok, names} -> Enum.map(names, &Path.join(curr, &1))
            {:error, _} -> []
          end

        walk_strip_binaries(children ++ rest, root, min_bytes, {c, b}, rem - 1)

      {:ok, %File.Stat{type: :regular, size: size}} when size >= min_bytes ->
        if DiskStats.compiled_binary?(curr, min_bytes: min_bytes) do
          _ = File.rm(curr)
          walk_strip_binaries(rest, root, min_bytes, {c + 1, b + size}, rem - 1)
        else
          walk_strip_binaries(rest, root, min_bytes, {c, b}, rem - 1)
        end

      _ ->
        walk_strip_binaries(rest, root, min_bytes, {c, b}, rem - 1)
    end
  end

  # --- Stage 5: Cargo Target Slot Hygiene ---

  defp prune_cargo_targets(state, mode) do
    cargo_root = Path.join(state.state_root, "cargo-target")

    if not File.dir?(cargo_root) do
      {0, 0}
    else
      active_slots = active_cargo_slots(state)
      max_gb = if mode == :aggressive, do: min(state.hygiene.cargo_slot_max_gb, 10.0), else: state.hygiene.cargo_slot_max_gb
      max_bytes = round(max_gb * @bytes_per_gb)

      {orphan_c, orphan_b} = remove_orphan_cargo_debug(cargo_root, state.bg_sup)
      {slot_c, slot_b} = sweep_cargo_project_dirs(cargo_root, active_slots, max_bytes, state.bg_sup)
      {orphan_c + slot_c, orphan_b + slot_b}
    end
  end

  defp remove_orphan_cargo_debug(cargo_root, bg_sup) do
    orphan = Path.join(cargo_root, "debug")

    if File.dir?(orphan) do
      size = DiskStats.dir_size_bytes(orphan, max_entries: 15_000)
      trash_and_delete_async(cargo_root, orphan, bg_sup)
      {1, size}
    else
      {0, 0}
    end
  end

  defp sweep_cargo_project_dirs(cargo_root, active_slots, max_bytes, bg_sup) do
    case File.ls(cargo_root) do
      {:ok, entries} ->
        Enum.reduce(entries, {0, 0}, fn entry, acc ->
          full = Path.join(cargo_root, entry)

          cond do
            String.starts_with?(entry, ".trash-") ->
              _ = File.rm_rf(full)
              acc

            String.starts_with?(entry, "slot-") ->
              maybe_prune_cargo_slot(cargo_root, full, entry, active_slots, max_bytes, bg_sup, acc)

            File.dir?(full) ->
              sweep_nested_slots(full, active_slots, max_bytes, bg_sup, acc)

            true ->
              acc
          end
        end)

      {:error, _} ->
        {0, 0}
    end
  end

  defp sweep_nested_slots(proj_dir, active_slots, max_bytes, bg_sup, acc) do
    case File.ls(proj_dir) do
      {:ok, slots} ->
        Enum.reduce(slots, acc, fn slot_name, inner ->
          full = Path.join(proj_dir, slot_name)

          cond do
            String.starts_with?(slot_name, ".trash-") ->
              _ = File.rm_rf(full)
              inner

            String.starts_with?(slot_name, "slot-") and File.dir?(full) ->
              maybe_prune_cargo_slot(proj_dir, full, slot_name, active_slots, max_bytes, bg_sup, inner)

            true ->
              inner
          end
        end)

      {:error, _} ->
        acc
    end
  end

  defp maybe_prune_cargo_slot(parent_dir, slot_path, slot_name, active_slots, max_bytes, bg_sup, {c, b}) do
    if MapSet.member?(active_slots, slot_name) do
      {c, b}
    else
      inc_bytes = remove_incremental_dirs(slot_path)
      slot_size = DiskStats.dir_size_bytes(slot_path, max_entries: 20_000)

      if slot_size > max_bytes do
        trash_and_delete_async(parent_dir, slot_path, bg_sup)
        {c + 1, b + inc_bytes + slot_size}
      else
        {if(inc_bytes > 0, do: c + 1, else: c), b + inc_bytes}
      end
    end
  end

  defp remove_incremental_dirs(slot_path) do
    ["debug/incremental", "release/incremental"]
    |> Enum.reduce(0, fn rel, acc ->
      inc = Path.join(slot_path, rel)

      if File.dir?(inc) do
        size = DiskStats.dir_size_bytes(inc, max_entries: 10_000)
        _ = File.rm_rf(inc)
        acc + size
      else
        acc
      end
    end)
  end

  defp trash_and_delete_async(parent_dir, target_path, bg_sup) do
    trash_name = ".trash-#{Path.basename(target_path)}-#{System.unique_integer([:positive])}"
    trash_path = Path.join(parent_dir, trash_name)

    case File.rename(target_path, trash_path) do
      :ok ->
        _ = Task.Supervisor.start_child(bg_sup, fn -> _ = File.rm_rf(trash_path) end)
        :ok

      {:error, _} ->
        _ = File.rm_rf(target_path)
        :ok
    end
  end

  # --- Stage 6: 48h DB Samples & Telemetry ---

  defp prune_db_samples(retention_hours, now) do
    if Process.whereis(CrescendoMaster.Repo) do
      cutoff = DateTime.add(now, -retention_hours * 3600, :second)
      Board.prune_progress_samples(cutoff) + Board.prune_quota_snapshots(cutoff)
    else
      0
    end
  rescue
    _ -> 0
  end

  defp record_telemetry_sample(state, master_disk, now) do
    if Process.whereis(CrescendoMaster.Repo) do
      nodes = safe_call(fn -> NodeRegistry.list_nodes(state.registry) end, [])
      online_slots = nodes |> Enum.filter(&(&1.status == :online)) |> Enum.map(& &1.slots) |> Enum.sum()
      active_leases = nodes |> Enum.map(&MapSet.size(&1.active_leases)) |> Enum.sum()
      summary = safe_call(fn -> Board.cycle_summary(hours: 24) end, %{})
      states = Map.get(summary, :work_item_states, %{})
      quota = safe_call(fn -> QuotaProbe.status(state.quota_probe) end, %{snapshots: %{}})

      node_disks =
        Map.new(nodes, fn n ->
          d = n.disk || %{}
          free_gb = if is_number(d["free_bytes"]), do: Float.round(d["free_bytes"] / @bytes_per_gb, 1), else: nil
          {n.node_id, %{"used_pct" => d["used_percent"], "free_gb" => free_gb, "pressure" => Atom.to_string(n.disk_pressure)}}
        end)

      quota_rem = extract_quota_remaining(quota[:snapshots] || %{})

      _ =
        Board.record_progress_sample(%{
          observed_at: now,
          active_leases: active_leases,
          online_slots: online_slots,
          items_ready: Map.get(states, "ready", 0),
          items_in_progress: Map.get(states, "in_progress", 0),
          items_verifying: Map.get(states, "verifying", 0),
          items_done_24h: Map.get(states, "done", 0),
          items_retired_24h: Map.get(states, "retired", 0),
          master_disk_free_bytes: master_disk && master_disk.free_bytes,
          master_disk_used_percent: master_disk && master_disk.used_percent,
          node_disks: node_disks,
          quota_remaining: quota_rem
        })
    end

    :ok
  rescue
    _ -> :ok
  end

  defp extract_quota_remaining(snapshots) when is_map(snapshots) do
    Map.new(snapshots, fn {pool_id, snap} ->
      pcts =
        (snap["windows"] || %{})
        |> Map.values()
        |> Enum.map(& &1["remaining_percent"])
        |> Enum.filter(&is_number/1)

      {to_string(pool_id), if(pcts == [], do: nil, else: Float.round(Enum.min(pcts) / 1, 1))}
    end)
  end

  defp extract_quota_remaining(_), do: %{}

  # --- Helpers ---

  defp measure_disk(fun, path) do
    case fun.(path) do
      {:ok, info} when is_map(info) -> info
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp update_local_node_disk(_state, nil, _pressure), do: :ok

  defp update_local_node_disk(state, disk, pressure) do
    disk_map = %{
      "mount" => disk.mount,
      "total_bytes" => disk.total_bytes,
      "used_bytes" => disk.used_bytes,
      "free_bytes" => disk.free_bytes,
      "used_percent" => disk.used_percent,
      "observed_at" => disk.observed_at
    }

    safe_call(fn -> NodeRegistry.update_node_disk(state.local_node_id, disk_map, pressure, state.registry) end, :ok)
  end

  defp sync_governor_disk_pause(state, master_disk, :hard) do
    free_gb = if master_disk, do: Float.round(master_disk.free_bytes / @bytes_per_gb, 1), else: 0.0
    used_pct = if master_disk, do: master_disk.used_percent, else: 100.0
    reason = "Master disk hard watermark reached (#{used_pct}% used, #{free_gb} GB free)"
    safe_call(fn -> Governor.set_disk_pause(true, reason, state.governor) end, :ok)
  end

  defp sync_governor_disk_pause(state, _master_disk, _pressure) do
    safe_call(fn -> Governor.set_disk_pause(false, nil, state.governor) end, :ok)
  end

  defp measure_directory_sizes(state) do
    %{
      workspaces_bytes: DiskStats.dir_size_bytes(state.workspace_root, max_entries: 15_000),
      cargo_target_bytes: DiskStats.dir_size_bytes(Path.join(state.state_root, "cargo-target"), max_entries: 15_000),
      evidence_bytes: DiskStats.dir_size_bytes(Path.join(state.state_root, "evidence"), max_entries: 15_000),
      artifacts_bytes: DiskStats.dir_size_bytes(Path.join(state.state_root, "artifacts"), max_entries: 15_000),
      transcripts_bytes: DiskStats.dir_size_bytes(Path.join(state.state_root, "transcripts"), max_entries: 15_000)
    }
  end

  defp active_workspace_keys(state) do
    orch = safe_call(fn -> Orchestrator.status(state.orchestrator) end, %{active_leases: %{}})

    orch
    |> Map.get(:active_leases, %{})
    |> Map.values()
    |> Enum.flat_map(fn meta ->
      if is_binary(meta[:project_id]) and is_binary(meta[:item_key]) do
        work_item_workspace_keys(meta[:project_id], meta[:item_key])
      else
        []
      end
    end)
    |> Enum.map(&Workspace.safe_key/1)
    |> MapSet.new()
  end

  defp active_transcript_paths(state) do
    orch = safe_call(fn -> Orchestrator.status(state.orchestrator) end, %{active_leases: %{}})

    orch
    |> Map.get(:active_leases, %{})
    |> Map.values()
    |> Enum.map(&Map.get(&1, :transcript_path))
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&Path.expand/1)
    |> MapSet.new()
  end

  defp active_cargo_slots(state) do
    orch = safe_call(fn -> Orchestrator.status(state.orchestrator) end, %{active_leases: %{}, report_card_projects: []})

    lease_slots =
      orch
      |> Map.get(:active_leases, %{})
      |> Map.values()
      |> Enum.map(&Map.get(&1, :slot))
      |> Enum.filter(&is_integer/1)
      |> Enum.map(&"slot-#{&1}")

    rc_slots =
      if Map.get(orch, :report_card_projects, []) != [], do: ["slot-report_card"], else: []

    MapSet.new(lease_slots ++ rc_slots)
  end

  defp work_item_workspace_keys(project_id, key) do
    [
      "#{project_id}_#{key}",
      "#{key}_verify_linux",
      "#{key}_verify_macos",
      "#{key}_verify_windows"
    ]
  end

  defp safe_terminal_work_items do
    if Process.whereis(CrescendoMaster.Repo), do: Board.list_terminal_work_item_keys(), else: []
  rescue
    _ -> []
  end

  defp file_size_or_zero(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{size: size}} -> size
      _ -> 0
    end
  end

  defp build_status(state) do
    reclaimed_24h = Enum.sum(Enum.map(state.reclaimed_history, &elem(&1, 1)))

    %{
      enabled: state.hygiene.enabled,
      pressure: state.pressure,
      master_disk: state.master_disk,
      directory_sizes: state.directory_sizes,
      last_sweep_at: state.last_sweep_at && DateTime.to_iso8601(state.last_sweep_at),
      last_sweep_stats: state.last_sweep_stats,
      reclaimed_bytes_24h: reclaimed_24h,
      watermarks: %{
        retention_hours: state.hygiene.retention_hours,
        soft_free_gb: state.hygiene.soft_free_gb,
        soft_used_percent: state.hygiene.soft_used_percent,
        hard_free_gb: state.hygiene.hard_free_gb,
        hard_used_percent: state.hygiene.hard_used_percent,
        cargo_slot_max_gb: state.hygiene.cargo_slot_max_gb,
        max_artifacts_mb: state.hygiene.max_artifacts_mb
      }
    }
  end

  defp default_status do
    d = Config.default_hygiene()

    %{
      enabled: d.enabled,
      pressure: :ok,
      master_disk: nil,
      directory_sizes: %{},
      last_sweep_at: nil,
      last_sweep_stats: %{},
      reclaimed_bytes_24h: 0,
      watermarks: %{
        retention_hours: d.retention_hours,
        soft_free_gb: d.soft_free_gb,
        soft_used_percent: d.soft_used_percent,
        hard_free_gb: d.hard_free_gb,
        hard_used_percent: d.hard_used_percent,
        cargo_slot_max_gb: d.cargo_slot_max_gb,
        max_artifacts_mb: d.max_artifacts_mb
      }
    }
  end

  defp parse_mode(:aggressive), do: :aggressive
  defp parse_mode("aggressive"), do: :aggressive
  defp parse_mode(:cycle), do: :cycle
  defp parse_mode("cycle"), do: :cycle
  defp parse_mode(_), do: :normal

  defp server_alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp server_alive?(name) when is_atom(name), do: Process.whereis(name) != nil
  defp server_alive?(_), do: false

  defp safe_broadcast_frame(registry, type, payload) do
    safe_call(fn -> NodeRegistry.broadcast_frame(type, payload, registry) end, 0)
  end

  defp safe_call(fun, fallback) do
    fun.()
  catch
    _, _ -> fallback
  end

  defp broadcast_update(status) do
    if Process.whereis(CrescendoMaster.PubSub) do
      Phoenix.PubSub.broadcast(CrescendoMaster.PubSub, "crescendo:updates", {:hygiene_updated, status})
    end
  end
end
