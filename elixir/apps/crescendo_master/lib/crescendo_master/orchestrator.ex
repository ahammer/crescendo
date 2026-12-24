defmodule CrescendoMaster.Orchestrator do
  @moduledoc """
  Closed-loop Master workstream orchestrator.

  Drives native SQLite `WorkItem`s automatically through every stage:
  1. **Auto-Triage & Selective 3-Model Council**: Untriaged items (`complexity == nil`)
     run `Triage.triage_item/2` (fast AGY Hydrogen -> selective 3-model Council on complex/high-risk/ambiguous).
  2. **Delivery Dispatch**: `Governor` weighted project slot + `Cluster.Scheduler` target OS node +
     `Routing.Resolver` (`claude` + `codex` + `agy:gemini` 3-way weighted primary delivery,
     `agy:3p` spillover, cross-provider escalation on retry >= 2). Streams events to per-run JSONL transcripts.
  3. **Auto-Verification & Tiered Cross-Provider Review**: Items in `"verifying"` run best-effort
     3-OS `Cluster.FanOut` + real distinct-family `Reviewer.review/5` on the real diff ->
     `ReviewPolicy.evaluate_merge_gate/4` -> merge or route back with blocking findings.
  """

  use GenServer
  require Logger

  alias CrescendoCore.Runtime.ProcessControl

  alias CrescendoMaster.{
    AutopilotRunner,
    Board,
    DiskHygiene,
    GitHubPR,
    Governor,
    QuotaProbe,
    ReportCardRunner,
    Reviewer,
    ReviewPolicy,
    Triage
  }

  alias CrescendoMaster.Cluster.{FanOut, LeaseManager, NodeRegistry}
  alias CrescendoMaster.Routing.{Catalog, PolicyState, Resolver}
  alias CrescendoMaster.Schema.WorkItem

  @default_poll_ms 5_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Triggers an immediate orchestration poll tick."
  @spec poll_now(GenServer.server()) :: :ok
  def poll_now(server \\ __MODULE__), do: GenServer.cast(server, :poll_now)

  @doc "Returns live in-flight run summaries for observability."
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @impl true
  def init(opts) do
    {:ok, bg_sup} = Task.Supervisor.start_link()
    state_root = Keyword.get(opts, :state_root, System.tmp_dir!())
    File.mkdir_p!(Path.join(state_root, "transcripts"))

    state = %{
      state_root: state_root,
      governor: Keyword.get(opts, :governor, Governor),
      registry: Keyword.get(opts, :registry, NodeRegistry),
      lease_manager: Keyword.get(opts, :lease_manager, LeaseManager),
      quota_probe: Keyword.get(opts, :quota_probe, QuotaProbe),
      bg_sup: bg_sup,
      poll_ms: Keyword.get(opts, :poll_ms, @default_poll_ms),
      auto_poll: Keyword.get(opts, :auto_poll, true),
      auto_triage: Keyword.get(opts, :auto_triage, true),
      auto_verify: Keyword.get(opts, :auto_verify, true),
      auto_autopilot: Keyword.get(opts, :auto_autopilot, true),
      active_leases: %{},
      triaging_keys: MapSet.new(),
      verifying_keys: MapSet.new(),
      autopilot_projects: MapSet.new(),
      report_card_projects: MapSet.new(),
      held_verifications: %{},
      waiting_reasons: %{},
      live_transcripts: %{}
    }

    if state.auto_poll do
      reconcile_orphaned_in_progress()
      Process.send_after(self(), :tick, 1_000)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       active_leases: state.active_leases,
       active_count: map_size(state.active_leases),
       triaging_keys: MapSet.to_list(state.triaging_keys),
       verifying_keys: MapSet.to_list(state.verifying_keys),
       report_card_projects: MapSet.to_list(state.report_card_projects),
       waiting_reasons: state.waiting_reasons,
       live_transcripts: state.live_transcripts
     }, state}
  end

  @impl true
  def handle_cast(:poll_now, state), do: {:noreply, run_tick(state)}

  @impl true
  def handle_info(:tick, state) do
    state = run_tick(state)
    Process.send_after(self(), :tick, state.poll_ms)
    {:noreply, state}
  end

  def handle_info({:triage_done, key}, state) do
    broadcast({:board_updated, key})
    {:noreply, %{state | triaging_keys: MapSet.delete(state.triaging_keys, key)}}
  end

  def handle_info({:autopilot_done, project_id}, state) do
    broadcast({:board_updated, project_id})
    {:noreply, %{state | autopilot_projects: MapSet.delete(state.autopilot_projects, project_id)}}
  end

  def handle_info({:report_card_done, project_id}, state) do
    broadcast({:board_updated, project_id})
    {:noreply, %{state | report_card_projects: MapSet.delete(state.report_card_projects, project_id)}}
  end

  def handle_info({:verify_done, key, sha, outcome}, state) do
    broadcast({:board_updated, key})

    held =
      case outcome do
        {:held_permanent, _reason} ->
          Map.put(state.held_verifications, key, %{sha: sha, retry_after: :on_sha_change})

        {:held_transient, _reason} ->
          Map.put(state.held_verifications, key, %{sha: sha, retry_after: System.monotonic_time(:millisecond) + 60_000})

        _ ->
          Map.delete(state.held_verifications, key)
      end

    {:noreply, %{state | verifying_keys: MapSet.delete(state.verifying_keys, key), held_verifications: held}}
  end

  def handle_info({:verify_done, key}, state) do
    broadcast({:board_updated, key})
    {:noreply, %{state | verifying_keys: MapSet.delete(state.verifying_keys, key)}}
  end

  def handle_info({:lease_update, lease_id, "task.event", %{"event" => ev}}, state) do
    write_transcript_event(state, lease_id, ev)
    state = append_live_event(state, lease_id, ev)
    broadcast({:run_event, lease_id, ev})
    {:noreply, state}
  end

  def handle_info({:lease_update, lease_id, "task.turn_result", payload}, state) do
    {:noreply, handle_turn_result(state, lease_id, payload)}
  end

  def handle_info({:lease_update, _lease_id, _other, _payload}, state), do: {:noreply, state}

  def handle_info({:lease_disconnected, lease_id, node_id}, state) do
    case Map.pop(state.active_leases, lease_id) do
      {nil, _} ->
        {:noreply, state}

      {meta, rest} ->
        Logger.warning("Re-queuing #{meta.item_key} after node #{node_id} disconnect (no attempt spent)")
        Governor.release(meta.project_id, meta.item_key, state.governor)
        if meta.run, do: Board.finish_run(meta.run, %{status: "disconnected", error_reason: "node #{node_id} disconnected"})

        if item = Board.get_work_item(meta.item_key) do
          _ = Board.update_work_item(item, %{state: "ready"})
          _ = Board.append_workpad(item, "Node #{node_id} disconnected; re-queued without spending an attempt.")
        end

        broadcast({:board_updated, meta.item_key})
        {:noreply, %{state | active_leases: rest}}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # --- Tick Pipeline ---

  defp run_tick(state) do
    projects = Board.list_projects(enabled_only: true)
    Enum.reduce(projects, state, &tick_project(&2, &1))
  end

  defp tick_project(state, project) do
    state
    |> maybe_advance_report_card_cycle(project)
    |> maybe_autopilot_project(project)
    |> maybe_triage_project(project)
    |> maybe_verify_project(project)
    |> maybe_dispatch_project(project)
  end

  defp maybe_advance_report_card_cycle(%{auto_autopilot: false} = state, _project), do: state

  defp maybe_advance_report_card_cycle(state, project) do
    if ReportCardRunner.enabled?(project) do
      project_active_leases =
        Enum.count(state.active_leases, fn {_lid, meta} -> meta.project_id == project.id end)

      case ReportCardRunner.evaluate_cycle_health(project) do
        {:closed, cycle} ->
          Logger.info("Closed Cycle ##{cycle.cycle_number} for #{project.id} (#{cycle.state}: #{cycle.close_reason})")
          state = cancel_project_leases(state, project.id, "cycle_#{cycle.state}")
          DiskHygiene.run_cycle_hygiene(project.id)
          broadcast({:board_updated, project.id})
          state

        {action, _} when action in [:ready_for_new_cycle, :report_card_pending] ->
          if project_active_leases == 0 and not MapSet.member?(state.report_card_projects, project.id) do
            launch_report_card_task(state, project)
          else
            state
          end

        _ ->
          state
      end
    else
      state
    end
  end

  defp launch_report_card_task(state, project) do
    parent = self()
    state_root = state.state_root

    {:ok, _} =
      Task.Supervisor.start_child(state.bg_sup, fn ->
        try do
          Logger.info("Launching live Report Card cycle for project #{project.id}")

          case ReportCardRunner.run_cycle_report_card(project, state_root: state_root) do
            {:ok, res} ->
              Logger.info(
                "Report Card Cycle ##{res.cycle.cycle_number} for #{project.id}: created=#{length(res.created)}, skipped=#{length(res.skipped)}, published=#{res.published_sha || "none"}"
              )

            {:error, reason} ->
              Logger.warning("Report Card cycle failed for #{project.id}: #{inspect(reason)}")
          end
        rescue
          e -> Logger.error("Report Card cycle crashed for #{project.id}: #{Exception.message(e)}")
        after
          send(parent, {:report_card_done, project.id})
        end
      end)

    %{state | report_card_projects: MapSet.put(state.report_card_projects, project.id)}
  end

  defp cancel_project_leases(state, project_id, reason) do
    {to_cancel, keep} =
      Enum.split_with(state.active_leases, fn {_lid, meta} -> meta.project_id == project_id end)

    Enum.each(to_cancel, fn {lid, meta} ->
      LeaseManager.cancel(lid, reason, state.lease_manager)
      Governor.release(meta.project_id, meta.item_key, state.governor)
    end)

    %{state | active_leases: Map.new(keep)}
  end

  defp maybe_autopilot_project(%{auto_autopilot: false} = state, _project), do: state

  defp maybe_autopilot_project(state, project) do
    if ReportCardRunner.enabled?(project) do
      state
    else
      do_maybe_autopilot_project(state, project)
    end
  end

  defp do_maybe_autopilot_project(state, project) do
    project_active_leases =
      Enum.count(state.active_leases, fn {_lid, meta} -> meta.project_id == project.id end)

    if not MapSet.member?(state.autopilot_projects, project.id) and
         AutopilotRunner.due?(project, state.state_root, project_active_leases: project_active_leases) do
      parent = self()
      state_root = state.state_root

      {:ok, _} =
        Task.Supervisor.start_child(state.bg_sup, fn ->
          try do
            Logger.info("Running Autopilot research scan for project #{project.id}")

            case AutopilotRunner.run_for_project(project, state_root: state_root) do
              {:ok, summary} ->
                Logger.info(
                  "Autopilot #{project.id}: proposed=#{summary.proposed}, created=#{length(summary.created)}, promoted=#{summary.promoted}"
                )

              {:error, reason} ->
                Logger.warning("Autopilot scan failed for #{project.id}: #{inspect(reason)}")
            end
          rescue
            e -> Logger.error("Autopilot scan crashed for #{project.id}: #{Exception.message(e)}")
          after
            send(parent, {:autopilot_done, project.id})
          end
        end)

      %{state | autopilot_projects: MapSet.put(state.autopilot_projects, project.id)}
    else
      state
    end
  end

  defp maybe_triage_project(%{auto_triage: false} = state, _project), do: state

  defp maybe_triage_project(state, project) do
    untriaged =
      Board.list_work_items(project_id: project.id, limit: 20)
      |> Enum.filter(&(&1.state in ["inbox", "ready"] and is_nil(&1.complexity) and not MapSet.member?(state.triaging_keys, &1.key)))

    Enum.reduce(untriaged, state, fn item, acc ->
      parent = self()

      {:ok, _} =
        Task.Supervisor.start_child(acc.bg_sup, fn ->
          try do
            Logger.info("Auto-triaging #{item.key} (#{item.title})")

            case Triage.triage_item(item) do
              {:ok, _} -> :ok
              {:error, reason} -> Logger.warning("Auto-triage failed for #{item.key}: #{inspect(reason)}")
            end
          after
            send(parent, {:triage_done, item.key})
          end
        end)

      %{acc | triaging_keys: MapSet.put(acc.triaging_keys, item.key)}
    end)
  end

  defp maybe_dispatch_project(state, project) do
    dispatchable =
      Board.dispatchable_items(project.id, 10)
      |> Enum.reject(&MapSet.member?(state.triaging_keys, &1.key))

    Governor.report_demand(project.id, length(dispatchable), state.governor)
    delivery_cap = effective_delivery_cap(state, project)

    Enum.reduce(dispatchable, state, fn item, acc ->
      active_for_project = count_project_leases(acc.active_leases, project.id)

      cond do
        acc.auto_triage and is_nil(item.complexity) ->
          acc

        active_for_project >= delivery_cap ->
          acc

        true ->
          maybe_dispatch_item(acc, project, item)
      end
    end)
  end

  defp effective_delivery_cap(state, project) do
    online_slots =
      try do
        state.registry
        |> CrescendoMaster.Cluster.NodeRegistry.list_nodes()
        |> Enum.filter(&(&1.status == :online))
        |> Enum.map(& &1.slots)
        |> Enum.sum()
        |> max(1)
      catch
        :exit, _ -> 1
      end

    base_cap = min(project.cap || online_slots, online_slots)
    verifying_pending? = Board.list_work_items(project_id: project.id, state: "verifying", limit: 1) != []

    if verifying_pending? and base_cap > 1 do
      base_cap - 1
    else
      base_cap
    end
  end

  defp count_project_leases(active_leases, project_id) do
    Enum.count(active_leases, fn {_lid, meta} -> meta.project_id == project_id end)
  end

  defp maybe_verify_project(%{auto_verify: false} = state, _project), do: state

  defp maybe_verify_project(state, project) do
    now = System.monotonic_time(:millisecond)

    verifying =
      Board.list_work_items(project_id: project.id, state: "verifying", limit: 10)
      |> Enum.reject(fn item ->
        MapSet.member?(state.verifying_keys, item.key) or verification_held?(state.held_verifications, item, now)
      end)

    Enum.reduce(verifying, state, fn item, acc ->
      parent = self()
      sha = item.pr_head_sha || "HEAD"
      opts = [registry: acc.registry, lease_manager: acc.lease_manager, quota_probe: acc.quota_probe, perform_merge: true]

      {:ok, _} =
        Task.Supervisor.start_child(acc.bg_sup, fn ->
          outcome =
            try do
              Logger.info("Auto-verifying #{item.key} (sha=#{sha})")

              case verify_and_review(item, opts) do
                {:ok, %{decision: :held, reason: reason}} ->
                  if String.contains?(reason, "autopilot_merge is disabled"),
                    do: {:held_permanent, reason},
                    else: {:held_transient, reason}

                {:ok, %{decision: dec}} ->
                  dec
              end
            rescue
              e ->
                Logger.error("Verification crashed for #{item.key}: #{Exception.message(e)}")
                {:held_transient, Exception.message(e)}
            end

          send(parent, {:verify_done, item.key, sha, outcome})
        end)

      %{acc | verifying_keys: MapSet.put(acc.verifying_keys, item.key)}
    end)
  end

  defp verification_held?(held_map, item, now) do
    sha = item.pr_head_sha || "HEAD"

    case Map.get(held_map, item.key) do
      %{sha: ^sha, retry_after: :on_sha_change} -> true
      %{sha: ^sha, retry_after: ts} when is_integer(ts) -> now < ts
      _ -> false
    end
  end

  defp maybe_dispatch_item(state, project, %WorkItem{} = item) do
    if already_active?(state, item.key) do
      state
    else
      quota_status = safe_quota_status(state.quota_probe)
      gain = PolicyState.gain_status(state.state_root).gain
      frontier? = PolicyState.frontier_status(state.state_root).enabled
      next_attempt = item.attempt_count + 1
      prev_family = if item.author_family, do: String.to_existing_atom(item.author_family)
      profile = %{"complexity" => item.complexity || "standard", "risk" => item.risk || "normal"}

      required_locks = required_locks_for(item)

      with {:ok, route} <-
             Resolver.resolve(profile, :delivery, {project.id, item.key},
               gain: gain,
               frontier_enabled: frontier?,
               pool_states: quota_status.pool_states,
               attempt: next_attempt,
               previous_family: prev_family,
               delivery_weights: configured_delivery_weights()
             ),
           {:ok, node} <-
             Governor.acquire(
               project.id,
               item.key,
               :delivery,
               [platform: item.platform, capabilities: item.required_capabilities, provider: route.provider, locks: required_locks],
               state.governor
             ),
           run_uid = "run_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
           transcript_path = Path.join([state.state_root, "transcripts", "#{run_uid}.jsonl"]),
           {:ok, run} <-
             Board.create_run(%{
               run_uid: run_uid,
               work_item_id: item.id,
               project_id: project.id,
               node_id: node.node_id,
               node_os: node.os,
               role: Atom.to_string(route.role),
               provider: Atom.to_string(route.provider),
               pool_id: route.pool_id,
               model: route.model,
               effort: route.effort,
               transcript_path: transcript_path
             }),
           slot = allocate_slot(state.active_leases, get_in(item.metadata || %{}, ["slot"])),
           task = build_delivery_task(project, item, route, slot, run),
           {:ok, lease_id} <-
             LeaseManager.dispatch(node.node_id, task, self(), server: state.lease_manager, locks: required_locks) do
        {:ok, _} =
          Board.update_work_item(item, %{
            state: "in_progress",
            attempt_count: next_attempt,
            branch_name: branch_name_for(item),
            author_provider: Atom.to_string(route.provider),
            author_model: route.model,
            author_family: Atom.to_string(route.family),
            metadata: Map.put(item.metadata || %{}, "slot", slot)
          })

        broadcast({:board_updated, item.key})

        meta = %{
          item_key: item.key,
          project_id: project.id,
          node_id: node.node_id,
          slot: slot,
          route: route,
          run: run,
          transcript_path: transcript_path,
          started_at: DateTime.utc_now()
        }

        state = %{state | waiting_reasons: Map.delete(state.waiting_reasons, item.key)}
        put_in(state.active_leases[lease_id], meta)
      else
        {:wait, reason} ->
          if Map.get(state.waiting_reasons, item.key) != reason do
            Logger.info("Work item #{item.key} waiting: #{reason}")
          end

          put_in(state.waiting_reasons[item.key], reason)

        {:error, reason} ->
          Governor.release(project.id, item.key, state.governor)
          Logger.warning("Failed to dispatch #{item.key}: #{inspect(reason)}")
          state
      end
    end
  end

  defp handle_turn_result(state, lease_id, payload) do
    case Map.pop(state.active_leases, lease_id) do
      {nil, _} ->
        state

      {meta, rest} ->
        Governor.release(meta.project_id, meta.item_key, state.governor)
        usage = payload["usage"] || %{}
        cost_micro = payload["cost_usd_micro"] || 0
        if cost_micro > 0, do: safe_record_spend(state.quota_probe, meta.route.pool_id, cost_micro)

        status = payload["status"] || "error"

        _ =
          Board.finish_run(meta.run, %{
            status: status,
            input_tokens: usage["input_tokens"] || 0,
            cached_tokens: usage["cache_read_tokens"] || 0,
            output_tokens: usage["output_tokens"] || 0,
            thinking_tokens: usage["thinking_tokens"] || 0,
            estimated_cost_usd_micro: cost_micro,
            error_reason: payload["error"]
          })

        if status == "rate_limited", do: safe_record_rate_limit(state.quota_probe, meta.route.pool_id)

        update_item_after_delivery(meta, status, payload)
        broadcast({:board_updated, meta.item_key})
        %{state | active_leases: rest}
    end
  end

  defp update_item_after_delivery(meta, "ok", payload) do
    if item = Board.get_work_item(meta.item_key) do
      project = Board.get_project(item.project_id)
      apply_successful_delivery(item, project, meta, payload)
    end
  end

  defp update_item_after_delivery(meta, status, payload) do
    if item = Board.get_work_item(meta.item_key) do
      apply_failed_delivery(item, status, payload)
    end
  end

  defp apply_successful_delivery(item, project, meta, payload) do
    workspace = payload["workspace"]
    structured = payload["structured_output"] || %{}
    local_mode? = get_in(project.config_json || %{}, ["delivery_mode"]) == "local_branch"
    summary_excerpt = payload["text"] |> to_string() |> String.trim() |> String.slice(-4_000, 4_000)

    next_meta =
      (item.metadata || %{})
      |> Map.put("workspace", workspace)
      |> Map.put("last_delivery_summary", summary_excerpt)

    if local_mode? do
      head_sha = structured["pr_head_sha"] || read_workspace_head_sha(workspace)
      land_local_delivery(item, meta, head_sha, next_meta)
    else
      land_github_pr_delivery(item, project, meta, payload, workspace, structured, next_meta)
    end
  end

  defp land_local_delivery(item, meta, head_sha, next_meta) when is_binary(head_sha) do
    {:ok, updated} = Board.update_work_item(item, %{state: "verifying", pr_head_sha: head_sha, metadata: next_meta})

    _ =
      Board.append_workpad(
        updated,
        "Branch #{updated.branch_name} committed (#{String.slice(head_sha, 0, 10)}) by #{meta.route.provider}/#{meta.route.model}; entering verification."
      )
  end

  defp land_local_delivery(item, meta, _head_sha, _next_meta) do
    {:ok, updated} = Board.update_work_item(item, %{state: "done"})
    _ = Board.append_workpad(updated, "Completed on #{meta.node_id} by #{meta.route.provider}/#{meta.route.model}.")
    DiskHygiene.reclaim_work_item_workspaces(updated)
  end

  defp land_github_pr_delivery(item, project, meta, payload, workspace, structured, next_meta) do
    {pr_url, pr_number, head_sha} = resolve_or_create_github_pr(item, project, payload, workspace, structured)

    if is_binary(pr_url) do
      {:ok, updated} =
        Board.update_work_item(item, %{
          state: "verifying",
          pr_url: pr_url,
          pr_number: pr_number,
          pr_head_sha: head_sha,
          metadata: next_meta
        })

      _ = Board.append_workpad(updated, "PR opened (#{pr_url}) by #{meta.route.provider}/#{meta.route.model} on #{meta.node_id}.")
    else
      apply_failed_delivery(item, "no_pr_produced", %{
        "error" => "delivery turn exited ok without commits or an open PR on #{item.branch_name}"
      })
    end
  end

  defp resolve_or_create_github_pr(item, project, payload, workspace, structured) do
    pr_url = structured["pr_url"] || extract_pr_url(payload["text"] || "")
    pr_number = structured["pr_number"] || extract_pr_number(pr_url)
    head_sha = structured["pr_head_sha"] || read_workspace_head_sha(workspace)

    cond do
      is_binary(pr_url) ->
        ensure_branch_pushed(item, workspace)
        {pr_url, pr_number, head_sha}

      is_binary(item.branch_name) ->
        lookup_or_push_pr(item, project, workspace, head_sha)

      true ->
        {nil, nil, head_sha}
    end
  end

  defp ensure_branch_pushed(item, workspace) do
    if is_binary(workspace) and File.dir?(workspace) and is_binary(item.branch_name) do
      refspec = "HEAD:refs/heads/#{item.branch_name}"

      case ProcessControl.run("git", ["push", "-u", "origin", refspec], cd: workspace, timeout_ms: 60_000, stdin: :null) do
        {:ok, {_, 0}} ->
          :ok

        _ ->
          _ =
            ProcessControl.run("git", ["push", "--force-with-lease", "-u", "origin", refspec],
              cd: workspace,
              timeout_ms: 60_000,
              stdin: :null
            )
      end
    end

    :ok
  end

  defp lookup_or_push_pr(item, project, workspace, head_sha) do
    case GitHubPR.view_pr(project.repo_slug, item.branch_name) do
      {:ok, %{"url" => url} = pr} when is_binary(url) ->
        {url, pr["number"] || extract_pr_number(url), pr["headRefOid"] || head_sha}

      _ ->
        maybe_push_and_create_pr(item, project, workspace, head_sha)
    end
  end

  defp maybe_push_and_create_pr(item, project, workspace, head_sha) do
    base = project.default_branch || "main"

    if is_binary(workspace) and File.dir?(workspace) and commits_ahead?(workspace, "origin/#{base}") do
      case ProcessControl.run("git", ["push", "-u", "origin", "HEAD:refs/heads/#{item.branch_name}"],
             cd: workspace,
             timeout_ms: 60_000,
             stdin: :null
           ) do
        {:ok, {_, 0}} ->
          body = """
          Automated delivery for Crescendo v2 work item **#{item.key}**.

          ## Summary
          #{item.description}

          ## Acceptance Criteria
          #{item.acceptance_criteria}
          """

          case GitHubPR.create_pr(project.repo_slug, item.branch_name, "#{item.key}: #{item.title}", base: base, body: body) do
            {:ok, %{"url" => url} = pr} when is_binary(url) ->
              {url, pr["number"] || extract_pr_number(url), pr["headRefOid"] || head_sha}

            {:error, reason} ->
              Logger.warning("Auto-creating GitHub PR for #{item.key} failed: #{inspect(reason)}")
              {nil, nil, head_sha}
          end

        {:ok, {out, code}} ->
          Logger.warning("Auto-pushing branch #{item.branch_name} failed (exit #{code}): #{String.slice(out, 0, 300)}")
          {nil, nil, head_sha}

        {:error, reason} ->
          Logger.warning("Auto-pushing branch #{item.branch_name} errored: #{inspect(reason)}")
          {nil, nil, head_sha}
      end
    else
      {nil, nil, head_sha}
    end
  end

  defp commits_ahead?(workspace, base_ref) do
    case ProcessControl.run("git", ["rev-list", "--count", "#{base_ref}..HEAD"], cd: workspace, timeout_ms: 10_000, stdin: :null) do
      {:ok, {out, 0}} ->
        case Integer.parse(String.trim(out)) do
          {n, _} when n > 0 -> true
          _ -> false
        end

      _ ->
        false
    end
  end

  defp apply_failed_delivery(item, "rate_limited", payload) do
    refunded = max((item.attempt_count || 1) - 1, 0)
    _ = Board.update_work_item(item, %{state: "ready", attempt_count: refunded})

    _ =
      Board.append_workpad(
        item,
        "Provider rate-limited/auth-failed (#{payload["error"] || "rate_limited"}); refunded attempt and re-queued on another pool."
      )
  end

  defp apply_failed_delivery(item, status, payload) do
    if item.attempt_count >= item.max_attempts do
      reason = "exhausted #{item.max_attempts} attempts: #{payload["error"] || status}"

      {:ok, retired} =
        Board.update_work_item(item, %{
          state: "retired",
          retired_reason: reason
        })

      if project = Board.get_project(item.project_id) do
        ReportCardRunner.close_retired_pr(project, retired, reason)
      end

      DiskHygiene.reclaim_work_item_workspaces(retired)
    else
      _ = Board.update_work_item(item, %{state: "ready"})

      _ =
        Board.append_workpad(
          item,
          "Attempt #{item.attempt_count} failed (#{status}: #{payload["error"]}); queued for cross-provider retry."
        )
    end
  end

  @doc "Runs best-effort 3-OS verification matrix + tiered cross-provider review + optional auto-merge for a PR/branch work item."
  @spec verify_and_review(WorkItem.t(), keyword()) :: {:ok, map()}
  def verify_and_review(%WorkItem{} = item, opts \\ []) do
    project = Board.get_project(item.project_id)
    sha = item.pr_head_sha || "HEAD"
    {:ok, matrix_res} = maybe_reuse_or_run_matrix(project, item, sha, opts)
    quota_status = safe_quota_status(Keyword.get(opts, :quota_probe, QuotaProbe))
    state_root = Keyword.get(opts, :state_root, Application.get_env(:crescendo_master, :state_root, System.tmp_dir!()))

    review_opts =
      opts
      |> Keyword.put_new(:pool_states, quota_status.pool_states)
      |> Keyword.put_new(:gain, PolicyState.gain_status(state_root).gain)
      |> Keyword.put_new(:frontier_enabled, true)

    existing_reviews = Board.list_reviews_for_sha(item.id, sha)

    case ReviewPolicy.plan_reviewers(item, review_opts) do
      {:ok, reviewer_routes} ->
        pending_routes = filter_unapproved_routes(reviewer_routes, existing_reviews)

        new_reviews =
          if pending_routes == [] do
            []
          else
            diff_text = fetch_diff_for_review(project, item)
            runner = Keyword.get(opts, :review_runner, default_review_runner(diff_text, opts))
            execute_reviews(pending_routes, item, sha, matrix_res, runner, review_opts)
          end

        apply_merge_gate(project, item, existing_reviews ++ new_reviews, matrix_res, review_opts)

      {:wait, reason} ->
        _ = Board.append_workpad(item, "Verification/review deferred (all reviewer pools waiting): #{reason}")
        {:ok, %{decision: :held, reason: reason, matrix: matrix_res, reviews: existing_reviews}}
    end
  end

  defp maybe_reuse_or_run_matrix(project, item, sha, opts) do
    cached =
      if sha != "HEAD" and not Keyword.get(opts, :force_verify, false) do
        Board.latest_passed_matrix_for_sha(item.id, sha)
      end

    case cached do
      %CrescendoMaster.Schema.VerificationMatrix{} = matrix ->
        {:ok, %{matrix: matrix, status: matrix.status, pr_head_sha: sha, results: matrix.results}}

      nil ->
        run_project_matrix(project, item, sha, opts)
    end
  end

  defp filter_unapproved_routes(routes, existing_reviews) do
    latest_by_pair =
      Enum.reduce(existing_reviews, %{}, fn r, acc ->
        Map.put(acc, {r.provider, r.family}, r.verdict)
      end)

    Enum.reject(routes, fn route ->
      Map.get(latest_by_pair, {Atom.to_string(route.provider), Atom.to_string(route.family)}) == "approve"
    end)
  end

  defp run_project_matrix(project, item, sha, opts) do
    case get_in(project.config_json || %{}, ["verification", "matrix"]) || [] do
      [] ->
        {:ok, %{matrix: nil, status: "skipped_all", pr_head_sha: sha, results: []}}

      targets ->
        workspace = get_in(item.metadata || %{}, ["workspace"])
        slot = get_in(item.metadata || %{}, ["slot"]) || 0
        proj_env = expand_slot_env(get_in(project.config_json || %{}, ["env"]) || %{}, slot)
        FanOut.run_matrix(item, sha, normalize_matrix_targets(targets, workspace, proj_env), opts)
    end
  end

  defp default_review_runner(diff_text, opts) do
    fn route, item, matrix_res ->
      case Reviewer.review(route, item, matrix_res, diff_text, opts) do
        {:ok, verdict_map} ->
          {:ok, verdict_map}

        {:error, reason} ->
          Logger.warning("Cross-provider reviewer #{route.provider}/#{route.model} failed: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp execute_reviews(routes, item, sha, matrix_res, runner, opts) when is_function(runner, 3) do
    author_fam_atom = Catalog.family_of(item.author_model, item.author_provider)
    author_fam = Atom.to_string(author_fam_atom)
    quota_probe = Keyword.get(opts, :quota_probe, QuotaProbe)

    Enum.flat_map(routes, fn route ->
      case run_single_review(route, item, sha, matrix_res, runner, author_fam, quota_probe) do
        {:ok, rec} ->
          [rec]

        {:error, _reason} ->
          try_fallback_review(route, author_fam_atom, item, sha, matrix_res, runner, author_fam, quota_probe, opts)
      end
    end)
  end

  defp execute_reviews(_routes, _item, _sha, _matrix_res, _runner, _opts), do: []

  defp run_single_review(route, item, sha, matrix_res, runner, author_fam, quota_probe) do
    case runner.(route, item, matrix_res) do
      {:ok, verdict_map} ->
        record_review_run(item, route, verdict_map["_run_meta"], quota_probe)

        {:ok, rec} =
          Board.record_review(%{
            work_item_id: item.id,
            pr_head_sha: sha,
            provider: Atom.to_string(route.provider),
            model: route.model,
            family: Atom.to_string(route.family),
            distinct_family: Atom.to_string(route.family) != author_fam,
            verdict: verdict_map["verdict"] || "approve",
            summary: verdict_map["summary"] || "",
            findings: Map.delete(verdict_map, "_run_meta")
          })

        {:ok, rec}

      {:error, {:review_failed, _provider, :rate_limited, _err} = reason} ->
        safe_record_rate_limit(quota_probe, route.pool_id)
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp try_fallback_review(failed_route, author_fam_atom, item, sha, matrix_res, runner, author_fam, quota_probe, opts) do
    quota_status = safe_quota_status(quota_probe)
    profile = %{"complexity" => item.complexity || "standard", "risk" => item.risk || "normal"}
    exclude = Enum.uniq([author_fam_atom, failed_route.family])
    fb_opts = Keyword.merge(opts, pool_states: quota_status.pool_states, exclude_families: exclude)

    case Resolver.resolve(profile, :reviewer, {item.key, :review_error_fallback}, fb_opts) do
      {:ok, fb_route} ->
        Logger.info("Retrying #{item.key} review on fallback reviewer #{fb_route.provider}/#{fb_route.model}")

        case run_single_review(fb_route, item, sha, matrix_res, runner, author_fam, quota_probe) do
          {:ok, rec} -> [rec]
          {:error, _} -> []
        end

      _ ->
        []
    end
  end

  defp record_review_run(item, route, %{usage: u, cost_usd_micro: cost}, quota_probe) do
    if cost > 0, do: safe_record_spend(quota_probe, route.pool_id, cost)

    {:ok, run} =
      Board.create_run(%{
        work_item_id: item.id,
        project_id: item.project_id,
        node_id: "master-review",
        node_os: Atom.to_string(ProcessControl.platform()),
        role: "reviewer",
        provider: Atom.to_string(route.provider),
        pool_id: route.pool_id,
        model: route.model,
        effort: route.effort
      })

    _ =
      Board.finish_run(run, %{
        status: "ok",
        input_tokens: u[:input_tokens] || 0,
        cached_tokens: u[:cache_read_tokens] || 0,
        output_tokens: u[:output_tokens] || 0,
        thinking_tokens: u[:thinking_tokens] || 0,
        estimated_cost_usd_micro: cost
      })

    :ok
  end

  defp record_review_run(_, _, _, _), do: :ok

  defp apply_merge_gate(project, item, reviews, matrix_res, opts) do
    case ReviewPolicy.evaluate_merge_gate(project, item, reviews, matrix_res.matrix, pool_states: Keyword.get(opts, :pool_states)) do
      {:allow_merge, info} ->
        maybe_post_pr_summary(project, item, reviews, matrix_res, "APPROVED", opts)

        case maybe_land_delivery(project, item, opts) do
          :ok ->
            {:ok, updated} = Board.update_work_item(item, %{state: "done"})

            _ =
              Board.append_workpad(
                updated,
                "Verified & approved (#{info.approvals} review(s), skipped_os=#{inspect(info.skipped_platforms)}); marked done."
              )

            DiskHygiene.reclaim_work_item_workspaces(updated)
            {:ok, %{decision: :merged, info: info, matrix: matrix_res, reviews: reviews}}

          {:error, reason} ->
            msg = "PR merge failed (#{inspect(reason)}); re-queued to rebase onto origin/#{project.default_branch || "main"} and re-verify."
            _ = Board.update_work_item(item, %{state: "ready"})
            _ = Board.append_workpad(item, msg)
            {:ok, %{decision: :changes_requested, blockers: [msg], matrix: matrix_res, reviews: reviews}}
        end

      {:request_changes, blockers} ->
        maybe_post_pr_summary(project, item, reviews, matrix_res, "CHANGES REQUESTED", opts)
        {:ok, updated} = Board.update_work_item(item, %{state: "ready"})
        _ = Board.append_workpad(updated, "Review/Matrix requested changes: #{Enum.join(blockers, "; ")}")
        {:ok, %{decision: :changes_requested, blockers: blockers, matrix: matrix_res, reviews: reviews}}

      {:hold, reason} ->
        _ = Board.append_workpad(item, "Verification/review held: #{reason}")
        {:ok, %{decision: :held, reason: reason, matrix: matrix_res, reviews: reviews}}
    end
  end

  defp maybe_post_pr_summary(project, item, reviews, matrix_res, verdict_label, opts) do
    if Keyword.get(opts, :perform_merge, false) and item.pr_number != nil do
      matrix_md = if matrix_res.results != [], do: FanOut.format_markdown(matrix_res), else: ""

      review_md =
        Enum.map_join(reviews, "\n", fn r ->
          "- **#{r.provider}/#{r.model}** (`#{r.family}`): **#{r.verdict}** — #{String.slice(r.summary || "", 0, 400)}"
        end)

      body = """
      ## Crescendo v2 Verification & Cross-Provider Review: #{verdict_label}

      #{matrix_md}

      ### Cross-Provider Reviews
      #{if review_md == "", do: "(none)", else: review_md}
      """

      _ = GitHubPR.post_comment(project.repo_slug, item.pr_number, String.trim(body))
    end

    :ok
  end

  defp maybe_land_delivery(project, item, opts) do
    if Keyword.get(opts, :perform_merge, false) do
      cond do
        item.pr_number != nil ->
          GitHubPR.merge_pr(project.repo_slug, item.pr_number)

        get_in(project.config_json || %{}, ["delivery_mode"]) == "local_branch" ->
          merge_local_branch(project, item)

        true ->
          :ok
      end
    else
      :ok
    end
  end

  defp merge_local_branch(project, item) do
    repo = get_in(project.config_json || %{}, ["local_repo_path"])
    ws = get_in(item.metadata || %{}, ["workspace"])

    if is_binary(repo) and is_binary(ws) and File.dir?(ws) and is_binary(item.branch_name) do
      _ = ProcessControl.run("git", ["push", repo, "HEAD:refs/heads/#{item.branch_name}"], cd: ws, timeout_ms: 30_000)
    end

    :ok
  end

  defp fetch_diff_for_review(project, item) do
    fetch_pr_diff(project.repo_slug, item.pr_number) ||
      fetch_local_diff(get_in(item.metadata || %{}, ["workspace"]), project.default_branch || "main", item.branch_name)
  end

  defp fetch_pr_diff(_repo, nil), do: nil

  defp fetch_pr_diff(repo_slug, pr_number) do
    case GitHubPR.pr_diff(repo_slug, pr_number) do
      {:ok, diff} when is_binary(diff) and diff != "" -> diff
      _ -> nil
    end
  end

  defp fetch_local_diff(ws, base, branch_name) when is_binary(ws) do
    if File.dir?(ws) do
      base_ref = resolve_diff_base_ref(ws, base)
      log_header = git_commit_provenance(ws, base_ref, branch_name)

      diff =
        case ProcessControl.run("git", ["diff", "#{base_ref}...HEAD"], cd: ws, timeout_ms: 15_000, retain_head_bytes: 200_000) do
          {:ok, {d, 0}} -> d
          _ -> ""
        end

      log_header <> "\n" <> diff
    else
      ""
    end
  end

  defp fetch_local_diff(_, _, _), do: ""

  defp resolve_diff_base_ref(ws, base) do
    case ProcessControl.run("git", ["rev-parse", "--verify", "origin/#{base}"], cd: ws, timeout_ms: 5_000, stdin: :null) do
      {:ok, {_, 0}} -> "origin/#{base}"
      _ -> base
    end
  end

  defp build_delivery_task(project, item, route, slot, run) do
    branch = branch_name_for(item)
    cfg = project.config_json || %{}
    local_mode? = cfg["delivery_mode"] == "local_branch"
    local_repo = cfg["local_repo_path"]
    proj_env = expand_slot_env(cfg["env"] || %{}, slot)
    hooks = build_effective_hooks(cfg["hooks"] || %{}, local_mode?, project.repo_slug, local_repo, project.default_branch, branch)

    delivery_instructions =
      if local_mode? do
        """
        You are working in an isolated git clone on branch `#{branch}` (branched from `#{project.default_branch}`).
        Implement the requested change cleanly, run the full test/lint checks, and commit your work with a clear commit message on `#{branch}`.
        Do NOT push to any external remote. Your final message should summarize the files changed and test results.
        """
      else
        """
        You are authorized by **Crescendo v2** (native Master work item `#{item.key}`, GitHub PR mode).
        NOTE: Crescendo v2 retired GitHub Issues and `symphony:ready` labels; this task is ALREADY authorized and tracked as `#{item.key}`. Do NOT create or edit GitHub Issues or labels.
        You are working in an isolated git clone of `#{project.repo_slug}` on branch `#{branch}` (branched from `origin/#{project.default_branch}`).
        Read `AGENTS.md` and any `.crescendo/autopilot/guidelines.md` for architecture and coding standards.
        Implement the requested change cleanly, run focused tests and checks for the touched crates/modules, commit with a clear commit message, push `git push -u origin #{branch}`, and open a GitHub PR targeting `#{project.default_branch}` (`gh pr create --repo #{project.repo_slug} --base #{project.default_branch} --head #{branch} --title "#{item.key}: #{item.title}" --body "..."`).
        Include the full PR URL in your final summary.
        """
      end

    prompt = """
    You are executing Crescendo work item #{item.key} for project #{project.name} (#{project.repo_slug}).

    ## Title
    #{item.title}

    ## Description
    #{item.description}

    ## Acceptance Criteria
    #{item.acceptance_criteria}

    ## Workpad / Prior Context
    #{item.workpad}

    ## Delivery Instructions
    #{delivery_instructions}
    """

    %{
      "kind" => "agent",
      "work_item" => item.key,
      "work_item_key" => item.key,
      "work_item_id" => item.id,
      "project_id" => project.id,
      "run_id" => run.id,
      "run_uid" => run.run_uid,
      "source_kind" => "delivery",
      "workspace_key" => "#{project.id}_#{item.key}",
      "hooks" => hooks,
      "env" => proj_env,
      "provider" => Atom.to_string(route.provider),
      "model" => route.model,
      "effort" => route.effort,
      "settings_json" => Map.get(route, :settings_json),
      "mode" => "auto",
      "timeout_ms" => delivery_timeout_ms(project, item),
      "prompt" => prompt
    }
  end

  @doc "Derives hardware resource locks (such as `[\"gpu\"]`) required by a work item."
  @spec required_locks_for(WorkItem.t()) :: [String.t()]
  def required_locks_for(%WorkItem{required_capabilities: caps}) do
    down = caps |> List.wrap() |> Enum.map(&String.downcase(to_string(&1)))
    if Enum.any?(down, &(&1 in ["gpu", "vulkan"])), do: ["gpu"], else: []
  end

  @doc "Computes the delivery worker turn timeout in milliseconds, scaling up for complex/GPU/perf work."
  @spec delivery_timeout_ms(map(), WorkItem.t()) :: pos_integer()
  def delivery_timeout_ms(project, %WorkItem{} = item) do
    delivery_cfg = get_in(project.config_json || %{}, ["delivery"]) || %{}
    base_ms = parse_timeout_ms(delivery_cfg["timeout_ms"], 1_800_000)
    complex_ms = parse_timeout_ms(delivery_cfg["complex_timeout_ms"], 3_600_000)

    heavy? =
      item.complexity in ["complex", "exceptional"] or
        required_locks_for(item) != [] or
        item.category in ["performance_budgets", "rendering_simulation"]

    if heavy?, do: max(complex_ms, base_ms), else: base_ms
  end

  defp parse_timeout_ms(v, _default) when is_integer(v) and v >= 60_000, do: v
  defp parse_timeout_ms(_, default), do: default

  defp configured_delivery_weights do
    case Application.get_env(:crescendo_master, :service_config) do
      %{routing: %{delivery_weights: %{} = w}} when map_size(w) > 0 -> w
      _ -> Catalog.delivery_weights()
    end
  end

  defp reconcile_orphaned_in_progress do
    Board.list_work_items(state: "in_progress", limit: 100)
    |> Enum.each(fn item ->
      Logger.warning("Reconciling orphaned in_progress item #{item.key} back to ready after Master restart")
      _ = Board.update_work_item(item, %{state: "ready"})
      _ = Board.append_workpad(item, "Reconciled back to ready after Master restart.")
    end)
  rescue
    _ -> :ok
  end

  defp git_commit_provenance(ws, base, branch) do
    log =
      case ProcessControl.run("git", ["log", "--stat", "#{base}..HEAD"], cd: ws, timeout_ms: 10_000) do
        {:ok, {out, 0}} -> String.trim(out)
        _ -> "(unable to read git log)"
      end

    "# Branch: #{branch || "unknown"} (base: #{base})\n# Commits on feature branch:\n#{log}\n"
  end

  defp build_effective_hooks(hooks, true, _repo_slug, local_repo, base_branch, branch) when is_binary(local_repo) do
    default_after_create =
      "git clone --branch #{base_branch} --single-branch #{local_repo} . && git checkout -b #{branch} && " <>
        "if [ -d '#{local_repo}/elixir/deps' ] && [ ! -d elixir/deps ]; then cp -a '#{local_repo}/elixir/deps' elixir/deps; fi"

    Map.put_new(hooks, "after_create", default_after_create)
  end

  defp build_effective_hooks(hooks, false, repo_slug, local_repo, base_branch, branch) when is_binary(repo_slug) do
    ref_flag =
      if is_binary(local_repo) and File.dir?(local_repo),
        do: "--reference-if-able '#{local_repo}' ",
        else: ""

    clone_url = "https://github.com/#{repo_slug}.git"

    default_after_create =
      "GIT_TERMINAL_PROMPT=0 git clone #{ref_flag}--branch #{base_branch} --single-branch #{clone_url} . && " <>
        "git checkout -B #{branch} origin/#{base_branch}"

    default_before_run = "GIT_TERMINAL_PROMPT=0 git fetch origin #{base_branch} --quiet || true"

    hooks
    |> Map.put_new("after_create", default_after_create)
    |> Map.put_new("before_run", default_before_run)
  end

  defp build_effective_hooks(hooks, _, _, _, _, _), do: hooks

  defp branch_name_for(%WorkItem{key: key}) do
    "crescendo/" <> String.downcase(String.replace(key, ~r/[^a-zA-Z0-9-]/, "-"))
  end

  defp read_workspace_head_sha(ws) when is_binary(ws) do
    case ProcessControl.run("git", ["rev-parse", "HEAD"], cd: ws, timeout_ms: 5_000) do
      {:ok, {sha, 0}} -> String.trim(sha)
      _ -> nil
    end
  end

  defp read_workspace_head_sha(_), do: nil

  defp normalize_matrix_targets(targets, workspace, proj_env) do
    Enum.map(targets, fn t ->
      raw_cmd = to_string(t["command"] || t[:command] || "true")
      cmd = if is_binary(workspace), do: "cd #{workspace} && #{raw_cmd}", else: raw_cmd

      %{
        platform: to_string(t["platform"] || t[:platform] || "linux"),
        command: cmd,
        display_command: raw_cmd,
        env: proj_env,
        requires: List.wrap(t["requires"] || t[:requires] || [])
      }
    end)
  end

  defp already_active?(state, key) do
    Enum.any?(state.active_leases, fn {_lid, meta} -> meta.item_key == key end)
  end

  defp allocate_slot(active_leases, preferred) do
    used = MapSet.new(active_leases, fn {_lid, meta} -> Map.get(meta, :slot) end)

    if is_integer(preferred) and preferred >= 0 and not MapSet.member?(used, preferred) do
      preferred
    else
      Enum.find(0..31, 0, &(not MapSet.member?(used, &1)))
    end
  end

  defp expand_slot_env(env, slot) when is_map(env) do
    slot_str = Integer.to_string(slot)

    env
    |> Map.new(fn {k, v} ->
      {k, String.replace(to_string(v), "${CRESCENDO_SLOT}", slot_str)}
    end)
    |> Map.put_new("CARGO_INCREMENTAL", "0")
    |> Map.put("CRESCENDO_SLOT", slot_str)
  end

  defp write_transcript_event(state, lease_id, ev) do
    case Map.get(state.active_leases, lease_id) do
      %{transcript_path: path} when is_binary(path) ->
        case Jason.encode(ev) do
          {:ok, encoded} -> _ = File.write(path, encoded <> "\n", [:append])
          {:error, _} -> :ok
        end

      _ ->
        :ok
    end
  end

  defp append_live_event(state, lease_id, ev) do
    existing = Map.get(state.live_transcripts, lease_id, [])
    put_in(state.live_transcripts[lease_id], Enum.take([ev | existing], 100))
  end

  defp safe_quota_status(probe) do
    QuotaProbe.status(probe)
  catch
    :exit, _ -> %{pool_states: %{}}
  end

  defp safe_record_spend(probe, pool_id, micro) do
    QuotaProbe.record_spend(pool_id, micro, probe)
  catch
    :exit, _ -> :ok
  end

  defp safe_record_rate_limit(probe, pool_id) do
    QuotaProbe.record_rate_limit(pool_id, 300_000, probe)
  catch
    :exit, _ -> :ok
  end

  defp extract_pr_url(text) do
    case Regex.run(~r{https://github\.com/[^/\s]+/[^/\s]+/pull/\d+}, text) do
      [url] -> url
      _ -> nil
    end
  end

  defp extract_pr_number(nil), do: nil

  defp extract_pr_number(url) do
    case Regex.run(~r{/pull/(\d+)}, url) do
      [_, n] -> String.to_integer(n)
      _ -> nil
    end
  end

  defp broadcast(event) do
    if Process.whereis(CrescendoMaster.PubSub) do
      Phoenix.PubSub.broadcast(CrescendoMaster.PubSub, "crescendo:updates", event)
    end
  end
end
