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

  @doc "Runs a single task assignment map, invoking `emit.(frame_type, payload)` for lifecycle and streaming events."
  @spec run_task(map(), Path.t(), (String.t(), map() -> any()), keyword()) :: {:ok, map()} | {:error, term()}
  def run_task(task, workspace_root, emit, opts \\ [])
      when is_map(task) and is_binary(workspace_root) and is_function(emit, 2) do
    lease_id = task["lease_id"] || "lease_local"
    ws_key = task["workspace_key"] || task["work_item"] || lease_id
    hooks = task["hooks"] || %{}
    env = Map.merge(%{"CRESCENDO_WORK_ITEM" => to_string(task["work_item"] || "")}, task["env"] || %{})

    emit.("task.ack", %{"lease_id" => lease_id})
    emit.("task.phase", %{"lease_id" => lease_id, "phase" => "workspace"})

    with {:ok, workspace} <- Workspace.prepare(workspace_root, ws_key, hooks: hooks, env: env) do
      try do
        emit.("task.phase", %{"lease_id" => lease_id, "phase" => "before_run"})

        case Workspace.run_hook(hooks, "before_run", workspace, env: env) do
          :ok ->
            execute_body(task, lease_id, workspace, env, emit, opts)

          {:error, reason} ->
            result = %{"lease_id" => lease_id, "status" => "error", "error" => inspect(reason)}
            emit.("task.turn_result", result)
            {:error, reason}
        end
      after
        emit.("task.phase", %{"lease_id" => lease_id, "phase" => "cleanup"})
        _ = Workspace.run_hook(hooks, "after_run", workspace, env: env)
      end
    else
      {:error, reason} ->
        result = %{"lease_id" => lease_id, "status" => "error", "error" => inspect(reason)}
        emit.("task.turn_result", result)
        {:error, reason}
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
end
