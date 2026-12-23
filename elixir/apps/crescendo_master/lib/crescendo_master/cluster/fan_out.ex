defmodule CrescendoMaster.Cluster.FanOut do
  @moduledoc """
  **Best-Effort Always** Cross-Platform 3-OS Verification Matrix Coordinator.

  Given a work item's PR `head_sha` and target OS matrix (`linux`, `macos`, `windows`):
  - Dispatches parallel verification workstreams to every target OS node currently online.
  - Marks sleeping/offline OS nodes cleanly as `skipped_offline` (NEVER blocking PR merge!).
  - Persists the full `VerificationMatrix` + per-OS `VerificationResult`s to SQLite and
    renders a compact markdown summary for the Cross-Provider PR Reviewer & GitHub PR comment.
  """

  alias CrescendoMaster.Board
  alias CrescendoMaster.Cluster.{LeaseManager, NodeRegistry, Scheduler}
  alias CrescendoMaster.Schema.WorkItem

  @type target :: %{
          required(:platform) => String.t(),
          required(:command) => String.t(),
          optional(:display_command) => String.t(),
          optional(:env) => map(),
          optional(:requires) => [String.t()],
          optional(:timeout_ms) => pos_integer()
        }

  @doc """
  Runs a parallel best-effort verification matrix across all configured target platforms.

  Options:
  - `:registry` — `NodeRegistry` server
  - `:lease_manager` — `LeaseManager` server
  - `:persist` — record results to SQLite (default `true`)
  - `:timeout_ms` — per-platform verification timeout (default `300_000`)
  - `:slot_wait_ms` — max wait when a matching node is online but busy (default `120_000`)
  - `:slot_poll_ms` — poll interval while waiting for a busy online node (default `2_000`)
  """
  @spec run_matrix(WorkItem.t(), String.t(), [target()], keyword()) :: {:ok, map()}
  def run_matrix(%WorkItem{} = item, pr_head_sha, targets, opts \\ []) when is_binary(pr_head_sha) and is_list(targets) do
    registry = Keyword.get(opts, :registry, NodeRegistry)
    lease_mgr = Keyword.get(opts, :lease_manager, LeaseManager)
    timeout_ms = Keyword.get(opts, :timeout_ms, 300_000)
    slot_wait_ms = Keyword.get(opts, :slot_wait_ms, 120_000)
    slot_poll_ms = Keyword.get(opts, :slot_poll_ms, 2_000)

    results =
      targets
      |> Task.async_stream(
        fn target ->
          run_platform_target(item, pr_head_sha, target, registry, lease_mgr, timeout_ms, slot_wait_ms, slot_poll_ms)
        end,
        max_concurrency: max(length(targets), 1),
        timeout: timeout_ms + slot_wait_ms + 15_000,
        on_timeout: :kill_task
      )
      |> Enum.zip(targets)
      |> Enum.map(fn
        {{:ok, res}, _t} ->
          res

        {{:exit, reason}, t} ->
          %{platform: t.platform, node_id: nil, status: "error", duration_ms: timeout_ms, summary: "timeout/exit: #{inspect(reason)}"}
      end)

    overall_status =
      cond do
        Enum.any?(results, &(&1.status in ["failed", "error"])) -> "failed"
        Enum.any?(results, &(&1.status == "passed")) -> "passed"
        true -> "skipped_all"
      end

    matrix_record =
      if Keyword.get(opts, :persist, true) do
        {:ok, rec} =
          Board.record_verification_matrix(
            %{
              work_item_id: item.id,
              pr_head_sha: pr_head_sha,
              status: overall_status,
              target_platforms: Enum.map(targets, & &1.platform)
            },
            results
          )

        rec
      end

    {:ok,
     %{
       matrix: matrix_record,
       status: overall_status,
       pr_head_sha: pr_head_sha,
       results: results
     }}
  end

  @doc "Formats a compact markdown verification matrix table for PR comments and Reviewer context."
  @spec format_markdown(map()) :: String.t()
  def format_markdown(%{pr_head_sha: sha, results: results}) do
    rows =
      Enum.map_join(results, "\n", fn r ->
        badge =
          case r.status do
            "passed" -> "PASS"
            "failed" -> "FAIL"
            "skipped_offline" -> "SKIPPED (offline)"
            other -> String.upcase(to_string(other))
          end

        cmd_col =
          case Map.get(r, :command) do
            c when is_binary(c) and c != "" -> "`#{String.slice(c, 0, 120)}`"
            _ -> "-"
          end

        "| `#{r.platform}` | `#{r.node_id || "-"}` | #{badge} | #{r.duration_ms}ms | #{cmd_col} | #{String.slice(to_string(r.summary || ""), 0, 140)} |"
      end)

    """
    ### Cross-Platform Verification Matrix (`#{String.slice(sha, 0, 10)}`)

    | OS | Node | Status | Duration | Command | Summary |
    | --- | --- | --- | --- | --- | --- |
    #{rows}
    """
    |> String.trim()
  end

  defp run_platform_target(item, pr_head_sha, target, registry, lease_mgr, default_timeout, slot_wait_ms, slot_poll_ms) do
    platform = to_string(field(target, :platform, "linux"))
    cmd = to_string(field(target, :command, "true"))
    display_cmd = to_string(field(target, :display_command, cmd))
    target_env = field(target, :env, %{})
    requires = List.wrap(field(target, :requires, []))
    timeout_ms = field(target, :timeout_ms, default_timeout)

    case acquire_platform_node(registry, platform, requires, slot_wait_ms, slot_poll_ms) do
      {:skip, reason} ->
        %{
          platform: platform,
          node_id: nil,
          status: "skipped_offline",
          duration_ms: 0,
          command: display_cmd,
          summary: reason
        }

      {:ok, node} ->
        dispatch_platform_target(item, pr_head_sha, platform, cmd, display_cmd, target_env, node, lease_mgr, timeout_ms)
    end
  end

  defp acquire_platform_node(registry, platform, requires, slot_wait_ms, slot_poll_ms) do
    deadline = System.monotonic_time(:millisecond) + max(slot_wait_ms, 0)
    do_acquire_platform_node(registry, platform, requires, deadline, max(slot_poll_ms, 10), slot_wait_ms, false)
  end

  defp do_acquire_platform_node(registry, platform, requires, deadline, slot_poll_ms, slot_wait_ms, waited?) do
    nodes = NodeRegistry.list_nodes(registry)

    case Scheduler.select_from_nodes(nodes, platform: platform, capabilities: requires) do
      {:ok, node} ->
        {:ok, node}

      {:wait, reason} ->
        if online_matching_node?(nodes, platform, requires) and System.monotonic_time(:millisecond) < deadline do
          Process.sleep(slot_poll_ms)
          do_acquire_platform_node(registry, platform, requires, deadline, slot_poll_ms, slot_wait_ms, true)
        else
          summary =
            if waited?,
              do: "online #{platform} node(s) remained busy after #{slot_wait_ms}ms: #{reason}",
              else: reason

          {:skip, summary}
        end
    end
  end

  defp online_matching_node?(nodes, platform, requires) do
    req_down = Enum.map(requires, &String.downcase(to_string(&1)))

    Enum.any?(nodes, fn node ->
      node.status == :online and
        Map.get(node, :disk_pressure, :ok) != :hard and
        (platform == "any" or String.downcase(to_string(node.os)) == String.downcase(platform)) and
        Enum.all?(req_down, fn cap ->
          Enum.any?(node.capabilities || [], &(String.downcase(to_string(&1)) == cap))
        end)
    end)
  end

  defp dispatch_platform_target(item, pr_head_sha, platform, cmd, display_cmd, target_env, node, lease_mgr, timeout_ms) do
    t0 = System.monotonic_time(:millisecond)

    task = %{
      "kind" => "command",
      "work_item" => "#{item.key}-verify-#{platform}",
      "work_item_key" => item.key,
      "work_item_id" => item.id,
      "project_id" => item.project_id,
      "source_kind" => "verification",
      "workspace_key" => "#{item.key}_verify_#{platform}",
      "ephemeral_workspace" => true,
      "command" => cmd,
      "env" => Map.merge(target_env, %{"CRESCENDO_PR_HEAD_SHA" => pr_head_sha, "CRESCENDO_PLATFORM" => platform}),
      "timeout_ms" => timeout_ms
    }

    case LeaseManager.dispatch(node.node_id, task, self(), server: lease_mgr) do
      {:ok, lease_id} ->
        await_verification_result(lease_id, platform, node.node_id, t0, timeout_ms)
        |> Map.put(:command, display_cmd)

      {:error, reason} ->
        %{
          platform: platform,
          node_id: node.node_id,
          status: "skipped_offline",
          duration_ms: 0,
          command: display_cmd,
          summary: "dispatch skipped: #{inspect(reason)}"
        }
    end
  end

  defp field(map, key, default), do: Map.get(map, key) || Map.get(map, Atom.to_string(key)) || default

  defp await_verification_result(lease_id, platform, node_id, t0, timeout_ms) do
    receive do
      {:lease_update, ^lease_id, "task.turn_result", %{"status" => "ok"} = payload} ->
        %{
          platform: platform,
          node_id: node_id,
          status: "passed",
          duration_ms: payload["duration_ms"] || System.monotonic_time(:millisecond) - t0,
          summary: first_line(payload["text"] || "passed")
        }

      {:lease_update, ^lease_id, "task.turn_result", payload} ->
        err_detail = tail_snippet(payload["text"] || "", 500)
        reason = payload["error"] || "failed"
        summary = if err_detail != "", do: "#{reason}: #{err_detail}", else: reason

        %{
          platform: platform,
          node_id: node_id,
          status: "failed",
          duration_ms: payload["duration_ms"] || System.monotonic_time(:millisecond) - t0,
          summary: summary
        }

      {:lease_disconnected, ^lease_id, ^node_id} ->
        %{
          platform: platform,
          node_id: node_id,
          status: "skipped_offline",
          duration_ms: System.monotonic_time(:millisecond) - t0,
          summary: "node disconnected during best-effort verification"
        }

      {:lease_update, ^lease_id, _other_type, _payload} ->
        await_verification_result(lease_id, platform, node_id, t0, timeout_ms)
    after
      timeout_ms ->
        %{
          platform: platform,
          node_id: node_id,
          status: "error",
          duration_ms: System.monotonic_time(:millisecond) - t0,
          summary: "verification timed out after #{timeout_ms}ms"
        }
    end
  end

  defp first_line(text) do
    text |> to_string() |> String.split(~r/\r?\n/, trim: true) |> List.last() || ""
  end

  defp tail_snippet(text, max_chars) do
    text
    |> to_string()
    |> String.trim()
    |> String.slice(-max_chars, max_chars)
    |> String.replace(~r/\s+/, " ")
  end
end
