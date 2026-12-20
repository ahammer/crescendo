defmodule CrescendoWorker.Executor do
  @moduledoc """
  Stateless workstream executor shared by remote macOS/Windows worker daemons
  AND the Linux Master's embedded local worker.

  Supports two execution modes per assigned lease:
  1. `"agent"` — prepares workspace, runs `before_run` hook, starts the requested
     `Runtime.Provider` (`agy`, `claude`, `codex`), executes the prompt turn, streams
     normalized `Runtime.Event`s back, and runs `after_run`.
  2. `"command"` — prepares workspace and runs a direct OS-native shell verification
     command (used for fast cross-platform 3-OS verification matrices).
  """

  alias CrescendoCore.Runtime.{Event, ProcessControl, Provider}
  alias CrescendoCore.Workspace
  alias CrescendoWorker.ArtifactHarvester

  @default_artifact_poll_ms 15_000

  @doc "Runs a single task assignment map, invoking `emit.(frame_type, payload)` for lifecycle and streaming events."
  @spec run_task(map(), Path.t(), (String.t(), map() -> any()), keyword()) :: {:ok, map()} | {:error, term()}
  def run_task(task, workspace_root, emit, opts \\ [])
      when is_map(task) and is_binary(workspace_root) and is_function(emit, 2) do
    lease_id = task["lease_id"] || "lease_local"
    ws_key = task["workspace_key"] || task["work_item"] || lease_id
    hooks = task["hooks"] || %{}
    {artifact_dir, env} = prepare_task_env(lease_id, task)

    emit.("task.ack", %{"lease_id" => lease_id})
    emit.("task.phase", %{"lease_id" => lease_id, "phase" => "workspace"})

    with {:ok, workspace} <- Workspace.prepare(workspace_root, ws_key, hooks: hooks, env: env) do
      run_prepared_workspace(task, lease_id, workspace_root, workspace, artifact_dir, hooks, env, emit, opts)
    else
      {:error, reason} ->
        _ = File.rm_rf(artifact_dir)
        result = %{"lease_id" => lease_id, "status" => "error", "error" => inspect(reason)}
        emit.("task.turn_result", result)
        {:error, reason}
    end
  end

  defp prepare_task_env(lease_id, task) do
    artifact_dir = Path.join(System.tmp_dir!(), "crescendo_art_#{Workspace.safe_key(lease_id)}")
    _ = File.mkdir_p(artifact_dir)

    env =
      %{
        "CARGO_INCREMENTAL" => "0",
        "CRESCENDO_WORK_ITEM" => to_string(task["work_item"] || ""),
        "CRESCENDO_ARTIFACT_DIR" => artifact_dir
      }
      |> Map.merge(task["env"] || %{})

    {artifact_dir, env}
  end

  defp run_prepared_workspace(task, lease_id, workspace_root, workspace, artifact_dir, hooks, env, emit, opts) do
    started_unix = System.os_time(:second)
    harvester = maybe_start_harvester(harvest_roots(artifact_dir, workspace, env, task), started_unix, opts)

    emit_with_flush = fn
      "task.turn_result", payload ->
        flush_and_stop_harvester(harvester)
        emit.("task.turn_result", payload)

      type, payload ->
        emit.(type, payload)
    end

    try do
      emit.("task.phase", %{"lease_id" => lease_id, "phase" => "before_run"})

      case Workspace.run_hook(hooks, "before_run", workspace, env: env) do
        :ok ->
          execute_body(task, lease_id, workspace, env, emit_with_flush, opts)

        {:error, reason} ->
          result = %{"lease_id" => lease_id, "status" => "error", "error" => inspect(reason)}
          emit_with_flush.("task.turn_result", result)
          {:error, reason}
      end
    after
      finalize_workspace(task, lease_id, workspace_root, workspace, artifact_dir, hooks, env, emit, harvester)
    end
  end

  defp finalize_workspace(task, lease_id, workspace_root, workspace, artifact_dir, hooks, env, emit, harvester) do
    flush_and_stop_harvester(harvester)
    emit.("task.phase", %{"lease_id" => lease_id, "phase" => "cleanup"})
    _ = Workspace.run_hook(hooks, "after_run", workspace, env: env)
    _ = File.rm_rf(artifact_dir)

    if task["ephemeral_workspace"] == true do
      _ = Workspace.remove(workspace_root, workspace, hooks: hooks, env: env)
    end
  end

  defp execute_body(%{"kind" => "command", "command" => cmd} = task, lease_id, workspace, env, emit, _opts) do
    emit.("task.phase", %{"lease_id" => lease_id, "phase" => "command"})
    timeout_ms = task["timeout_ms"] || 300_000
    t0 = System.monotonic_time(:millisecond)

    result =
      case ProcessControl.run_shell(cmd, cd: workspace, env: env, timeout_ms: timeout_ms, retain_tail_bytes: 262_144) do
        {:ok, {out, 0}} ->
          %{
            "lease_id" => lease_id,
            "status" => "ok",
            "text" => out,
            "duration_ms" => System.monotonic_time(:millisecond) - t0,
            "workspace" => workspace
          }

        {:ok, {out, code}} ->
          %{
            "lease_id" => lease_id,
            "status" => "error",
            "text" => out,
            "error" => "command_exit_#{code}",
            "duration_ms" => System.monotonic_time(:millisecond) - t0,
            "workspace" => workspace
          }

        {:error, reason} ->
          %{
            "lease_id" => lease_id,
            "status" => "error",
            "error" => inspect(reason),
            "duration_ms" => System.monotonic_time(:millisecond) - t0,
            "workspace" => workspace
          }
      end

    emit.("task.turn_result", result)
    {:ok, result}
  end

  defp execute_body(task, lease_id, workspace, env, emit, opts) do
    emit.("task.phase", %{"lease_id" => lease_id, "phase" => "agent"})
    provider_name = task["provider"] || "agy"
    providers_cfg = Keyword.get(opts, :providers, %{})
    cmd = get_in(providers_cfg, [to_string(provider_name), "command"]) || to_string(provider_name)
    mode = parse_mode(task["mode"])
    timeout_ms = task["timeout_ms"] || 1_800_000

    with {:ok, mod} <- Provider.module_for(provider_name),
         {:ok, session} <-
           mod.start_session(workspace,
             command: cmd,
             model: task["model"],
             effort: task["effort"],
             settings_json: task["settings_json"],
             mode: mode,
             conversation_id: task["conversation_id"],
             env: env
           ) do
      try do
        on_event = fn %Event{} = ev ->
          emit.("task.event", %{"lease_id" => lease_id, "event" => Event.to_map(ev)})
        end

        case mod.run_turn(session, task["prompt"] || "",
               json_schema: task["json_schema"],
               timeout_ms: timeout_ms,
               on_event: on_event
             ) do
          {:ok, turn_res, _updated} ->
            payload = %{
              "lease_id" => lease_id,
              "status" => Atom.to_string(turn_res.status),
              "text" => turn_res.text,
              "structured_output" => turn_res[:structured_output],
              "conversation_id" => turn_res[:conversation_id],
              "usage" => turn_res[:usage] || %{},
              "cost_usd_micro" => turn_res[:cost_usd_micro] || 0,
              "observed_model" => turn_res[:observed_model],
              "error" => if(turn_res[:error], do: inspect(turn_res[:error])),
              "workspace" => workspace
            }

            emit.("task.turn_result", payload)
            {:ok, payload}

          {:error, reason} ->
            payload = %{"lease_id" => lease_id, "status" => "error", "error" => inspect(reason)}
            emit.("task.turn_result", payload)
            {:error, reason}
        end
      after
        mod.stop_session(session)
      end
    else
      {:error, reason} ->
        payload = %{"lease_id" => lease_id, "status" => "error", "error" => inspect(reason)}
        emit.("task.turn_result", payload)
        {:error, reason}
    end
  end

  defp parse_mode("read_only"), do: :read_only
  defp parse_mode("plan"), do: :plan
  defp parse_mode("accept_edits"), do: :accept_edits
  defp parse_mode(:read_only), do: :read_only
  defp parse_mode(:plan), do: :plan
  defp parse_mode(_), do: :auto

  defp harvest_roots(artifact_dir, workspace, env, task) do
    env_roots =
      [
        Map.get(env, "CRESCENDO_EVIDENCE_DIR"),
        Map.get(env, "METALRAIN_SYMPHONY_EVIDENCE_ROOT")
      ] ++ List.wrap(task["artifact_dirs"] || [])

    [artifact_dir, workspace | env_roots]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp maybe_start_harvester(roots, started_unix, opts) do
    case Keyword.get(opts, :on_artifact) do
      fun when is_function(fun, 1) ->
        poll_ms = Keyword.get(opts, :artifact_poll_ms, @default_artifact_poll_ms)
        harvest_opts = Keyword.get(opts, :harvest_opts, [])

        spawn_link(fn ->
          harvester_loop(roots, started_unix, %{}, fun, poll_ms, harvest_opts)
        end)

      _ ->
        nil
    end
  end

  defp harvester_loop(roots, started_unix, seen, on_artifact, poll_ms, harvest_opts) do
    receive do
      {:flush_and_stop, caller, ref} ->
        _ = ArtifactHarvester.harvest_once(roots, started_unix, seen, on_artifact, harvest_opts)
        send(caller, {:harvester_flushed, ref})
        :ok
    after
      poll_ms ->
        next_seen = ArtifactHarvester.harvest_once(roots, started_unix, seen, on_artifact, harvest_opts)
        harvester_loop(roots, started_unix, next_seen, on_artifact, poll_ms, harvest_opts)
    end
  end

  defp flush_and_stop_harvester(nil), do: :ok

  defp flush_and_stop_harvester(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      ref = make_ref()
      send(pid, {:flush_and_stop, self(), ref})

      receive do
        {:harvester_flushed, ^ref} -> :ok
      after
        10_000 ->
          Process.exit(pid, :kill)
          :ok
      end
    else
      :ok
    end
  end
end
