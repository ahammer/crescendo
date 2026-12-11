defmodule CrescendoMaster.Orchestrator do
  @moduledoc """
  Master-side workstream orchestrator loop.

  Drives native SQLite `WorkItem`s through:
  1. **Triage & Scorecarding**: Fast single-model AGY triage or selective 3-model `Council`.
  2. **Dispatch**: `Governor` weighted project slot + `Cluster.Scheduler` target OS node +
     `Routing.Resolver` (`agy:gemini` primary, `agy:3p` spillover, `$20` plan protection,
     cross-provider escalation on retry >= 2).
  3. **Execution**: Streams events from local Linux or remote Mac/Windows worker via `LeaseManager`,
     updating SQLite `Run` records and broadcasting live updates over `CrescendoMaster.PubSub`.
  4. **Verification & Tiered Cross-Provider Auto-Merge**: Runs best-effort 3-OS `Cluster.FanOut`
     matrix + distinct-family `ReviewPolicy` (1 review for low/normal risk, dual for high/complex),
     then merges approved PRs via `GitHubPR` when `autopilot_merge: true`.
  """

  use GenServer
  require Logger

  alias CrescendoMaster.{Board, GitHubPR, Governor, QuotaProbe, ReviewPolicy}
  alias CrescendoMaster.Cluster.{FanOut, LeaseManager}
  alias CrescendoMaster.Routing.{Catalog, PolicyState, Resolver}
  alias CrescendoMaster.Schema.WorkItem

  @default_poll_ms 10_000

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
    poll_ms = Keyword.get(opts, :poll_ms, @default_poll_ms)

    state = %{
      state_root: Keyword.get(opts, :state_root, System.tmp_dir!()),
      governor: Keyword.get(opts, :governor, Governor),
      lease_manager: Keyword.get(opts, :lease_manager, LeaseManager),
      quota_probe: Keyword.get(opts, :quota_probe, QuotaProbe),
      poll_ms: poll_ms,
      auto_poll: Keyword.get(opts, :auto_poll, true),
      active_leases: %{},
      live_transcripts: %{}
    }

    if state.auto_poll, do: Process.send_after(self(), :tick, 1_000)
    {:ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       active_leases: state.active_leases,
       active_count: map_size(state.active_leases),
       live_transcripts: state.live_transcripts
     }, state}
  end

  @impl true
  def handle_cast(:poll_now, state) do
    {:noreply, run_tick(state)}
  end

  @impl true
  def handle_info(:tick, state) do
    state = run_tick(state)
    Process.send_after(self(), :tick, state.poll_ms)
    {:noreply, state}
  end

  def handle_info({:lease_update, lease_id, "task.event", %{"event" => ev}}, state) do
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

  defp run_tick(state) do
    projects = Board.list_projects(enabled_only: true)
    Enum.reduce(projects, state, &tick_project(&2, &1))
  end

  defp tick_project(state, project) do
    dispatchable = Board.dispatchable_items(project.id, 10)
    Governor.report_demand(project.id, length(dispatchable), state.governor)

    Enum.reduce(dispatchable, state, fn item, acc ->
      maybe_dispatch_item(acc, project, item)
    end)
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

      with {:ok, route} <-
             Resolver.resolve(profile, :delivery, {project.id, item.key},
               gain: gain,
               frontier_enabled: frontier?,
               pool_states: quota_status.pool_states,
               attempt: next_attempt,
               previous_family: prev_family
             ),
           {:ok, node} <-
             Governor.acquire(
               project.id,
               item.key,
               :delivery,
               [platform: item.platform, capabilities: item.required_capabilities, provider: route.provider],
               state.governor
             ),
           {:ok, run} <-
             Board.create_run(%{
               work_item_id: item.id,
               project_id: project.id,
               node_id: node.node_id,
               node_os: node.os,
               role: Atom.to_string(route.role),
               provider: Atom.to_string(route.provider),
               pool_id: route.pool_id,
               model: route.model,
               effort: route.effort
             }),
           task = build_delivery_task(project, item, route),
           {:ok, lease_id} <- LeaseManager.dispatch(node.node_id, task, self(), server: state.lease_manager) do
        {:ok, _} =
          Board.update_work_item(item, %{
            state: "in_progress",
            attempt_count: next_attempt,
            author_provider: Atom.to_string(route.provider),
            author_model: route.model,
            author_family: Atom.to_string(route.family)
          })

        broadcast({:board_updated, item.key})

        meta = %{
          item_key: item.key,
          project_id: project.id,
          node_id: node.node_id,
          route: route,
          run: run,
          started_at: DateTime.utc_now()
        }

        put_in(state.active_leases[lease_id], meta)
      else
        {:wait, _reason} ->
          state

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
      structured = payload["structured_output"] || %{}
      pr_url = structured["pr_url"] || extract_pr_url(payload["text"] || "")
      pr_number = structured["pr_number"] || extract_pr_number(pr_url)
      pr_sha = structured["pr_head_sha"]

      if pr_url do
        {:ok, updated} =
          Board.update_work_item(item, %{
            state: "verifying",
            pr_url: pr_url,
            pr_number: pr_number,
            pr_head_sha: pr_sha
          })

        _ = Board.append_workpad(updated, "PR opened (#{pr_url}) by #{meta.route.provider}/#{meta.route.model} on #{meta.node_id}.")
      else
        {:ok, updated} = Board.update_work_item(item, %{state: "done"})
        _ = Board.append_workpad(updated, "Completed on #{meta.node_id} by #{meta.route.provider}/#{meta.route.model}.")
      end
    end
  end

  defp update_item_after_delivery(meta, status, payload) do
    if item = Board.get_work_item(meta.item_key) do
      if item.attempt_count >= item.max_attempts do
        _ =
          Board.update_work_item(item, %{
            state: "retired",
            retired_reason: "exhausted #{item.max_attempts} attempts: #{payload["error"] || status}"
          })
      else
        _ = Board.update_work_item(item, %{state: "ready"})

        _ =
          Board.append_workpad(
            item,
            "Attempt #{item.attempt_count} failed (#{status}: #{payload["error"]}); queued for cross-provider retry."
          )
      end
    end
  end

  @doc "Runs best-effort 3-OS verification matrix + tiered cross-provider review + optional auto-merge for a PR work item."
  @spec verify_and_review(WorkItem.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def verify_and_review(%WorkItem{} = item, opts \\ []) do
    project = Board.get_project(item.project_id)
    sha = item.pr_head_sha || "HEAD"
    {:ok, matrix_res} = run_project_matrix(project, item, sha, opts)
    {:ok, reviewer_routes} = ReviewPolicy.plan_reviewers(item, opts)
    reviews = execute_reviews(reviewer_routes, item, sha, matrix_res, Keyword.get(opts, :review_runner))
    apply_merge_gate(project, item, reviews, matrix_res, opts)
  end

  defp run_project_matrix(project, item, sha, opts) do
    case get_in(project.config_json || %{}, ["verification", "matrix"]) || [] do
      [] -> {:ok, %{matrix: nil, status: "skipped_all", pr_head_sha: sha, results: []}}
      targets -> FanOut.run_matrix(item, sha, normalize_matrix_targets(targets), opts)
    end
  end

  defp execute_reviews(routes, item, sha, matrix_res, runner) when is_function(runner, 3) do
    author_fam = to_string(Catalog.family_of(item.author_model, item.author_provider))

    Enum.map(routes, fn route ->
      {:ok, verdict_map} = runner.(route, item, matrix_res)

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
          findings: verdict_map
        })

      rec
    end)
  end

  defp execute_reviews(_routes, _item, _sha, _matrix_res, _runner), do: []

  defp apply_merge_gate(project, item, reviews, matrix_res, opts) do
    case ReviewPolicy.evaluate_merge_gate(project, item, reviews, matrix_res.matrix) do
      {:allow_merge, info} ->
        if Keyword.get(opts, :perform_merge, false) and item.pr_number, do: _ = GitHubPR.merge_pr(project.repo_slug, item.pr_number)
        {:ok, _} = Board.update_work_item(item, %{state: "done"})
        {:ok, %{decision: :merged, info: info, matrix: matrix_res, reviews: reviews}}

      {:request_changes, blockers} ->
        {:ok, _} = Board.update_work_item(item, %{state: "ready"})
        {:ok, _} = Board.append_workpad(item, "Review/Matrix requested changes: #{Enum.join(blockers, "; ")}")
        {:ok, %{decision: :changes_requested, blockers: blockers, matrix: matrix_res, reviews: reviews}}

      {:hold, reason} ->
        {:ok, %{decision: :held, reason: reason, matrix: matrix_res, reviews: reviews}}
    end
  end

  defp build_delivery_task(project, item, route) do
    prompt = """
    You are executing Crescendo work item #{item.key} for repository #{project.repo_slug}.

    ## Title
    #{item.title}

    ## Description
    #{item.description}

    ## Acceptance Criteria
    #{item.acceptance_criteria}

    ## Workpad / Prior Context
    #{item.workpad}

    Implement the change cleanly on a feature branch, run tests, push your branch, and open a GitHub PR referencing #{item.key}.
    """

    %{
      "kind" => "agent",
      "work_item" => item.key,
      "workspace_key" => "#{project.id}_#{item.key}",
      "hooks" => get_in(project.config_json || %{}, ["hooks"]) || %{},
      "provider" => Atom.to_string(route.provider),
      "model" => route.model,
      "effort" => route.effort,
      "mode" => "auto",
      "prompt" => prompt
    }
  end

  defp normalize_matrix_targets(targets) do
    Enum.map(targets, fn t ->
      %{
        platform: to_string(t["platform"] || t[:platform] || "linux"),
        command: to_string(t["command"] || t[:command] || "true"),
        requires: List.wrap(t["requires"] || t[:requires] || [])
      }
    end)
  end

  defp already_active?(state, key) do
    Enum.any?(state.active_leases, fn {_lid, meta} -> meta.item_key == key end)
  end

  defp append_live_event(state, lease_id, ev) do
    existing = Map.get(state.live_transcripts, lease_id, [])
    updated = [ev | existing] |> Enum.take(100)
    put_in(state.live_transcripts[lease_id], updated)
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
