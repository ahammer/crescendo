defmodule CrescendoMaster.ReportCardRunner do
  @moduledoc """
  Cycle-gated Live Report Card & Balanced Debt-Repayment Engine.

  Drives an endless, non-stalling loop per enabled project:
    `report_card` (all slots idle -> live GPU/benchmark/lint probes -> grade + update
    `docs/project-report-card.md` on `main` -> emit 8–10 flat, disjoint, category-balanced
    work items)
      -> `executing` (all worker slots run in parallel until 100% done/retired OR 4h hard deadline)
      -> `completed` / `timed_out` (close stale unmerged PRs, record cycle metrics + cooldowns)
      -> next `report_card`.
  """

  require Logger

  alias CrescendoCore.Runtime.{ProcessControl, Provider}
  alias CrescendoMaster.{Board, DiskHygiene, GitHubPR, QuotaProbe}
  alias CrescendoMaster.Routing.{PolicyState, Resolver}
  alias CrescendoMaster.Schema.{Cycle, Project, WorkItem}
  alias CrescendoWorker.ArtifactHarvester

  @categories ~w(
    performance_budgets
    correctness_tests
    sandbox_ux_dx
    rendering_simulation
    showcase_games
    architecture_modularization
    debt_cruft
  )

  @hardware_capabilities ~w(gpu vulkan metal xcode msvc dx12 docker)

  @report_card_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["summary", "ratings", "report_card_markdown", "proposals"],
    "properties" => %{
      "summary" => %{"type" => "string"},
      "ratings" => %{
        "type" => "array",
        "items" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["area", "status", "observed", "gap"],
          "properties" => %{
            "area" => %{"type" => "string"},
            "status" => %{"type" => "string", "enum" => ~w(green yellow red unassessed)},
            "observed" => %{"type" => "string"},
            "gap" => %{"type" => "string"}
          }
        }
      },
      "report_card_markdown" => %{"type" => "string"},
      "proposals" => %{
        "type" => "array",
        "items" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => [
            "title",
            "category",
            "touched_paths",
            "description",
            "acceptance_criteria",
            "complexity",
            "risk",
            "platform",
            "required_capabilities",
            "composite_score",
            "rationale",
            "re_scoped_reason"
          ],
          "properties" => %{
            "title" => %{"type" => "string"},
            "category" => %{"type" => "string", "enum" => @categories},
            "touched_paths" => %{"type" => "array", "items" => %{"type" => "string"}},
            "description" => %{"type" => "string"},
            "acceptance_criteria" => %{"type" => "string"},
            "complexity" => %{"type" => "string", "enum" => ~w(routine standard complex exceptional)},
            "risk" => %{"type" => "string", "enum" => ~w(low normal high)},
            "platform" => %{"type" => "string", "enum" => ~w(any linux macos windows)},
            "required_capabilities" => %{
              "type" => "array",
              "items" => %{"type" => "string", "enum" => @hardware_capabilities}
            },
            "composite_score" => %{"type" => "number"},
            "rationale" => %{"type" => "string"},
            "re_scoped_reason" => %{"type" => "string"}
          }
        }
      }
    }
  }

  @doc "Returns true iff cycle-gated Report Card mode is enabled for `project`."
  @spec enabled?(Project.t()) :: boolean()
  def enabled?(%Project{} = project), do: config(project).enabled

  @doc "Parses normalized report-card cycle configuration for `project`."
  @spec config(Project.t()) :: map()
  def config(%Project{config_json: cfg}) do
    raw = get_in(cfg || %{}, ["report_card"]) || %{}

    %{
      enabled: raw["enabled"] == true,
      frontier_enabled: Map.get(raw, "frontier_enabled", true) == true,
      batch_size: clamp_int(raw["batch_size"], 9, 1, 30),
      max_cycle_hours: parse_positive_float(raw["max_cycle_hours"], 4.0),
      max_attempts: clamp_int(raw["max_attempts"], 3, 1, 10),
      cooldown_cycles: clamp_int(raw["cooldown_cycles"], 2, 0, 10),
      max_per_category: clamp_int(raw["max_per_category"], 3, 1, 20),
      category_caps: normalize_category_caps(raw["category_caps"] || %{"architecture_modularization" => 2}),
      focus: normalize_optional_string(raw["focus"]),
      context_docs: normalize_context_docs(raw["context_docs"]),
      publish_path: to_string(raw["publish_path"] || "docs/project-report-card.md"),
      publish_to_main: Map.get(raw, "publish_to_main", true) == true,
      publish_check_command: raw["publish_check_command"],
      probes: List.wrap(raw["probes"] || [])
    }
  end

  @doc """
  Evaluates the current cycle state for `project`, closing completed or timed-out cycles
  and signaling when the project is drained and ready to launch the next Report Card.
  """
  @spec evaluate_cycle_health(Project.t(), keyword()) ::
          {:disabled, nil}
          | {:executing, Cycle.t()}
          | {:closed, Cycle.t()}
          | {:draining, non_neg_integer()}
          | {:report_card_pending, Cycle.t()}
          | {:ready_for_new_cycle, nil}
  def evaluate_cycle_health(%Project{} = project, opts \\ []) do
    cfg = config(project)

    if not cfg.enabled do
      {:disabled, nil}
    else
      now = Keyword.get(opts, :now, DateTime.utc_now())

      case Board.active_cycle(project.id) do
        %Cycle{state: "report_card"} = cycle ->
          {:report_card_pending, cycle}

        %Cycle{state: "executing"} = cycle ->
          evaluate_executing_cycle(project, cycle, cfg, now, opts)

        nil ->
          active_count = count_in_flight_items(project.id)
          if active_count > 0, do: {:draining, active_count}, else: {:ready_for_new_cycle, nil}
      end
    end
  end

  @doc """
  Runs a full Report Card cycle for `project`:
  1. Syncs clean `main` workspace & executes configured live GPU/benchmark/audit probes.
  2. Invokes the Report Card planning agent to grade pillars, draft updated markdown, and propose work.
  3. Enforces cooldowns, file disjointness, and per-category debt caps in code.
  4. Persists the `ReportCard`, optionally publishes `docs/project-report-card.md` to `main`,
     creates the flat independent batch in `ready`, and transitions the cycle to `executing`.
  """
  @spec run_cycle_report_card(Project.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_cycle_report_card(%Project{} = project, opts \\ []) do
    cfg = config(project)
    state_root = Keyword.get(opts, :state_root, Application.get_env(:crescendo_master, :state_root, System.tmp_dir!()))
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, cycle} <- ensure_report_card_cycle(project, cfg, now),
         {:ok, workspace} <- prepare_report_card_workspace(project, state_root, opts),
         source_sha = read_head_sha(workspace),
         evidence_dir = Path.join([state_root, "evidence", project.id, "cycles", "cycle-#{cycle.cycle_number}"]),
         :ok <- reset_evidence_dir(evidence_dir),
         probe_started_unix = System.os_time(:second),
         probe_results = run_probes(project, workspace, evidence_dir, cfg.probes, opts),
         _ = harvest_report_card_images(project, cycle, evidence_dir, probe_started_unix, state_root),
         {:ok, agent_out} <- run_report_card_agent(project, cycle, workspace, source_sha, probe_results, cfg, state_root, opts) do
      finalize_report_card(project, cycle, workspace, source_sha, evidence_dir, probe_results, agent_out, cfg, opts)
    else
      {:error, reason} ->
        Logger.warning("Report Card failed for #{project.id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Enforces flat independent batch selection:
  - Deduplicates against active items & open PRs
  - Enforces 2-cycle cooldown on recently retired items (unless explicitly re-scoped)
  - Rejects overlapping `touched_paths` within the same batch
  - Enforces hard per-category caps (`category_caps` + `max_per_category`)
  """
  @spec select_balanced_batch([map()], [WorkItem.t()], [map()], [WorkItem.t()], map()) :: %{
          selected: [map()],
          skipped: [map()]
        }
  def select_balanced_batch(proposals, existing_items, open_prs, retired_cooldown_items, cfg) when is_list(proposals) do
    existing_titles =
      existing_items
      |> Enum.reject(&(&1.state == "retired"))
      |> Enum.map(&normalize_title(&1.title))
      |> MapSet.new()

    pr_titles = open_prs |> Enum.map(&normalize_title(&1["title"] || "")) |> MapSet.new()
    blocked_titles = MapSet.union(existing_titles, pr_titles)
    cooldown_titles = retired_cooldown_items |> Enum.map(&normalize_title(&1.title)) |> MapSet.new()

    sorted = Enum.sort_by(proposals, &(-parse_score(&1["composite_score"])))

    init = %{
      selected: [],
      skipped: [],
      seen_titles: blocked_titles,
      used_paths: MapSet.new(),
      cat_counts: %{}
    }

    final =
      Enum.reduce(sorted, init, fn prop, acc ->
        if length(acc.selected) >= cfg.batch_size do
          acc
        else
          evaluate_proposal(prop, acc, cooldown_titles, cfg)
        end
      end)

    %{selected: Enum.reverse(final.selected), skipped: Enum.reverse(final.skipped)}
  end

  @doc "Closes an unmerged GitHub PR for a retired or timed-out item (best-effort)."
  @spec close_retired_pr(Project.t() | nil, WorkItem.t(), String.t(), keyword()) :: :ok
  def close_retired_pr(project, item, reason, opts \\ [])

  def close_retired_pr(%Project{} = project, %WorkItem{pr_number: pr} = item, reason, opts) when is_integer(pr) do
    if get_in(project.config_json || %{}, ["delivery_mode"]) != "local_branch" do
      closer = Keyword.get(opts, :pr_closer, &GitHubPR.close_pr/3)
      msg = "Closing unmerged PR for retired Crescendo work item **#{item.key}**: #{reason}"

      case closer.(project.repo_slug, pr, msg) do
        :ok -> :ok
        {:error, err} -> Logger.warning("Failed to close retired PR ##{pr} for #{item.key}: #{inspect(err)}")
      end
    end

    :ok
  end

  def close_retired_pr(_, _, _, _), do: :ok

  # --- Cycle Health & Closing ---

  defp evaluate_executing_cycle(project, cycle, cfg, now, opts) do
    items = Board.list_cycle_work_items(cycle.id)
    non_terminal = Enum.reject(items, &(&1.state in ["done", "retired"]))

    cond do
      items != [] and non_terminal == [] ->
        {:ok, closed} = close_cycle(cycle, items, "completed", "all #{length(items)} items reached terminal state", 0, now)
        {:closed, closed}

      cycle.deadline_at != nil and DateTime.compare(now, cycle.deadline_at) != :lt ->
        reason = "cycle ##{cycle.cycle_number} hard deadline reached (#{cfg.max_cycle_hours}h)"
        retired_items = retire_stragglers(project, non_terminal, reason, opts)
        all_items = Enum.filter(items, &(&1.state in ["done", "retired"])) ++ retired_items
        {:ok, closed} = close_cycle(cycle, all_items, "timed_out", reason, length(non_terminal), now)
        {:closed, closed}

      true ->
        {:executing, cycle}
    end
  end

  defp retire_stragglers(project, items, reason, opts) do
    Enum.map(items, fn item ->
      {:ok, updated} = Board.update_work_item(item, %{state: "retired", retired_reason: reason})
      _ = Board.append_workpad(updated, "Retired at cycle close: #{reason}")
      close_retired_pr(project, updated, reason, opts)
      DiskHygiene.reclaim_work_item_workspaces(updated)
      updated
    end)
  end

  defp close_cycle(cycle, items, final_state, reason, timed_out_count, now) do
    done_items = Enum.filter(items, &(&1.state == "done"))
    retired_items = Enum.filter(items, &(&1.state == "retired"))
    duration_sec = max(DateTime.diff(now, cycle.started_at, :second), 0)

    exec_sec =
      if cycle.execution_started_at,
        do: max(DateTime.diff(now, cycle.execution_started_at, :second), 0),
        else: 0

    metrics =
      (cycle.metrics || %{})
      |> Map.merge(%{
        "duration_seconds" => duration_sec,
        "execution_seconds" => exec_sec,
        "items_total" => length(items),
        "items_done" => length(done_items),
        "items_retired" => length(retired_items),
        "items_timed_out" => timed_out_count,
        "category_counts" => count_by_category(items),
        "landed_by_category" => count_by_category(done_items),
        "cost_usd_micro" => Board.cycle_spend_micro(cycle.id)
      })

    Board.update_cycle(cycle, %{
      state: final_state,
      closed_at: now,
      close_reason: reason,
      metrics: metrics
    })
  end

  defp count_by_category(items) do
    Enum.frequencies_by(items, &(&1.category || "uncategorized"))
  end

  defp normalize_ratings(ratings) when is_map(ratings), do: ratings

  defp normalize_ratings(ratings) when is_list(ratings) do
    Map.new(ratings, fn r ->
      area = to_string(r["area"] || "general")

      {area,
       %{
         "status" => to_string(r["status"] || "unassessed"),
         "observed" => to_string(r["observed"] || ""),
         "gap" => to_string(r["gap"] || "")
       }}
    end)
  end

  defp normalize_ratings(_), do: %{}

  defp count_in_flight_items(project_id) do
    Board.list_work_items(project_id: project_id, limit: 100)
    |> Enum.count(&(&1.state in ["ready", "in_progress", "verifying"]))
  end

  # --- Report Card Execution ---

  defp ensure_report_card_cycle(project, cfg, now) do
    case Board.active_cycle(project.id) do
      %Cycle{state: "report_card"} = existing ->
        if existing.target_batch_size != cfg.batch_size do
          Board.update_cycle(existing, %{target_batch_size: cfg.batch_size})
        else
          {:ok, existing}
        end

      _ ->
        Board.start_cycle(project.id, %{
          state: "report_card",
          target_batch_size: cfg.batch_size,
          started_at: now
        })
    end
  end

  defp prepare_report_card_workspace(project, state_root, opts) do
    case Keyword.get(opts, :workspace) do
      ws when is_binary(ws) ->
        {:ok, ws}

      nil ->
        ws = Path.join([state_root, "workspaces", "#{project.id}_report_card"])
        base = project.default_branch || "main"
        local_repo = get_in(project.config_json || %{}, ["local_repo_path"])
        local_mode? = get_in(project.config_json || %{}, ["delivery_mode"]) == "local_branch"

        sync_report_card_repo(ws, project.repo_slug, local_repo, base, local_mode?)
    end
  end

  defp sync_report_card_repo(ws, repo_slug, local_repo, base, local_mode?) do
    File.mkdir_p!(Path.dirname(ws))

    if File.dir?(Path.join(ws, ".git")) do
      script = "GIT_TERMINAL_PROMPT=0 git fetch origin #{base} --quiet && git checkout #{base} && git reset --hard origin/#{base}"

      case ProcessControl.run_shell(script, cd: ws, timeout_ms: 90_000, stdin: :null) do
        {:ok, {_, 0}} -> {:ok, ws}
        other -> {:error, {:report_card_sync_failed, other}}
      end
    else
      src = if local_mode? and is_binary(local_repo), do: local_repo, else: "https://github.com/#{repo_slug}.git"

      ref_flag =
        if not local_mode? and is_binary(local_repo) and File.dir?(local_repo), do: "--reference-if-able '#{local_repo}' ", else: ""

      script = "GIT_TERMINAL_PROMPT=0 git clone #{ref_flag}--branch #{base} --single-branch '#{src}' '#{ws}'"

      case ProcessControl.run_shell(script, timeout_ms: 120_000, stdin: :null) do
        {:ok, {_, 0}} -> {:ok, ws}
        other -> {:error, {:report_card_clone_failed, other}}
      end
    end
  end

  defp reset_evidence_dir(dir) do
    _ = File.rm_rf(dir)
    File.mkdir_p(dir)
  end

  defp run_probes(project, workspace, evidence_dir, probes, opts) do
    runner = Keyword.get(opts, :probe_runner, &default_probe_runner/4)
    base_env = expand_probe_env(project, evidence_dir)

    probes
    |> chunk_probe_groups()
    |> Enum.reduce(%{}, fn
      {:seq, probe}, acc ->
        {name, res} = run_single_probe(probe, workspace, evidence_dir, base_env, runner)
        Map.put(acc, name, res)

      {:par, group_probes}, acc ->
        group_probes
        |> Task.async_stream(
          &run_single_probe(&1, workspace, evidence_dir, base_env, runner),
          max_concurrency: min(length(group_probes), 4),
          timeout: :infinity,
          ordered: false
        )
        |> Enum.reduce(acc, fn
          {:ok, {name, res}}, inner ->
            Map.put(inner, name, res)

          {:exit, reason}, inner ->
            Map.put(inner, "probe_exit_#{System.unique_integer([:positive])}", %{"status" => "error", "summary" => inspect(reason)})
        end)
    end)
  end

  defp chunk_probe_groups(probes) do
    probes
    |> Enum.chunk_by(fn p ->
      case p["parallel_group"] || p[:parallel_group] do
        g when is_binary(g) and g != "" -> {:par, g}
        _ -> {:seq, make_ref()}
      end
    end)
    |> Enum.map(fn
      [single] ->
        case single["parallel_group"] || single[:parallel_group] do
          g when is_binary(g) and g != "" -> {:par, [single]}
          _ -> {:seq, single}
        end

      many ->
        {:par, many}
    end)
  end

  defp run_single_probe(probe, workspace, evidence_dir, base_env, runner) do
    name = to_string(probe["name"] || probe[:name] || "probe")
    {name, runner.(probe, workspace, evidence_dir, base_env)}
  end

  defp default_probe_runner(probe, workspace, evidence_dir, base_env) do
    name = to_string(probe["name"] || probe[:name] || "probe")
    cmd = to_string(probe["command"] || probe[:command] || "true")
    timeout_ms = probe["timeout_ms"] || probe[:timeout_ms] || 180_000
    log_path = Path.join(evidence_dir, "#{sanitize_filename(name)}.log")
    t0 = System.monotonic_time(:millisecond)

    case ProcessControl.run_shell(cmd,
           cd: workspace,
           env: base_env,
           timeout_ms: timeout_ms,
           retain_tail_bytes: 262_144,
           stdin: :null
         ) do
      {:ok, {out, 0}} ->
        _ = File.write(log_path, out)

        %{
          "status" => "passed",
          "exit_code" => 0,
          "duration_ms" => System.monotonic_time(:millisecond) - t0,
          "summary" => tail_excerpt(out, 1_200),
          "log_path" => log_path
        }

      {:ok, {out, code}} ->
        _ = File.write(log_path, out)

        %{
          "status" => "failed",
          "exit_code" => code,
          "duration_ms" => System.monotonic_time(:millisecond) - t0,
          "summary" => tail_excerpt(out, 1_600),
          "log_path" => log_path
        }

      {:error, reason} ->
        _ = File.write(log_path, "probe error: #{inspect(reason)}\n")

        %{
          "status" => "error",
          "exit_code" => nil,
          "duration_ms" => System.monotonic_time(:millisecond) - t0,
          "summary" => "probe error: #{inspect(reason)}",
          "log_path" => log_path
        }
    end
  end

  defp expand_probe_env(project, evidence_dir) do
    raw = get_in(project.config_json || %{}, ["env"]) || %{}

    raw
    |> Map.new(fn {k, v} ->
      {k, String.replace(to_string(v), "${CRESCENDO_SLOT}", "report_card")}
    end)
    |> Map.put_new("CARGO_INCREMENTAL", "0")
    |> Map.put("CRESCENDO_SLOT", "report_card")
    |> Map.put("CRESCENDO_EVIDENCE_DIR", evidence_dir)
  end

  defp harvest_report_card_images(project, cycle, evidence_dir, since_unix, state_root) do
    {entries, _seen} = ArtifactHarvester.scan_new_images([evidence_dir], since_unix, %{}, max_images: 24)
    art_root = Path.join(state_root, "artifacts")
    subdir = "cycle_#{cycle.id}"
    dest_dir = Path.join(art_root, subdir)
    node_os = Atom.to_string(ProcessControl.platform())

    Enum.each(entries, fn entry ->
      uid = "art_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      safe_name = entry.filename |> Path.basename() |> String.replace(~r/[^A-Za-z0-9._-]+/, "_")
      storage_rel = Path.join(subdir, "#{uid}_#{safe_name}")
      dest = Path.join(art_root, storage_rel)
      sha256 = Base.encode16(:crypto.hash(:sha256, entry.bytes), case: :lower)
      now = DateTime.utc_now()

      with :ok <- File.mkdir_p(dest_dir),
           :ok <- File.write(dest, entry.bytes),
           {:ok, art} <-
             Board.record_artifact(%{
               uid: uid,
               project_id: project.id,
               cycle_id: cycle.id,
               node_id: "report-card",
               node_os: node_os,
               source_kind: "report_card",
               filename: safe_name,
               rel_path: entry.rel_path,
               content_type: entry.content_type,
               byte_size: entry.byte_size,
               storage_path: storage_rel,
               sha256: sha256,
               captured_at: now,
               expires_at: DateTime.add(now, 48 * 3600, :second)
             }) do
        if Process.whereis(CrescendoMaster.PubSub) do
          Phoenix.PubSub.broadcast(CrescendoMaster.PubSub, "crescendo:updates", {:artifact_captured, art.uid})
        end
      end
    end)

    :ok
  rescue
    _ -> :ok
  end

  defp run_report_card_agent(project, cycle, workspace, source_sha, probe_results, cfg, state_root, opts) do
    existing_items = Board.list_work_items(project_id: project.id, limit: 80)
    retired_cooldown = Board.recent_retired_cycle_items(project.id, cfg.cooldown_cycles)
    open_prs = fetch_open_prs(project, opts)
    prev_cycles = Board.list_cycles(project_id: project.id, limit: 3)

    prompt =
      build_report_card_prompt(
        project,
        cycle,
        workspace,
        source_sha,
        probe_results,
        existing_items,
        retired_cooldown,
        open_prs,
        prev_cycles,
        cfg
      )

    case Keyword.get(opts, :agent_runner) do
      runner when is_function(runner, 4) ->
        runner.(project, workspace, prompt, state_root)

      nil ->
        default_agent_runner(project, workspace, prompt, state_root, cfg)
    end
  end

  defp default_agent_runner(project, workspace, prompt, state_root, cfg) do
    quota_status = safe_quota_status()
    gain = PolicyState.gain_status(state_root).gain
    frontier? = cfg.frontier_enabled
    profile = if frontier?, do: %{"complexity" => "exceptional", "risk" => "normal"}, else: %{"complexity" => "complex", "risk" => "normal"}

    with {:ok, route} <-
           Resolver.resolve(profile, :research, {project.id, :report_card},
             gain: gain,
             frontier_enabled: frontier?,
             pool_states: quota_status.pool_states
           ),
         :ok <-
           Logger.info(
             "Running Report Card planner for #{project.id} on #{route.provider}/#{route.model} (tier=#{route.tier}, frontier=#{frontier?})"
           ),
         {:ok, mod} <- Provider.module_for(route.provider),
         {:ok, session} <-
           mod.start_session(workspace,
             model: route.model,
             effort: route.effort,
             settings_json: Map.get(route, :settings_json),
             mode: :read_only
           ) do
      try do
        case mod.run_turn(session, prompt, json_schema: @report_card_schema, timeout_ms: 600_000) do
          {:ok, %{status: :ok, structured_output: %{} = out} = res, _} ->
            if res.cost_usd_micro > 0, do: safe_record_spend(route.pool_id, res.cost_usd_micro)
            {:ok, out}

          {:ok, %{status: status, error: err}, _} ->
            if status == :rate_limited, do: safe_record_rate_limit(route.pool_id)
            {:error, {:report_card_turn_failed, route.provider, status, err}}

          {:error, reason} ->
            {:error, reason}
        end
      after
        mod.stop_session(session)
      end
    end
  end

  defp finalize_report_card(project, cycle, workspace, source_sha, evidence_dir, probe_results, agent_out, cfg, opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    existing_items = Board.list_work_items(project_id: project.id, limit: 80)
    retired_cooldown = Board.recent_retired_cycle_items(project.id, cfg.cooldown_cycles)
    open_prs = fetch_open_prs(project, opts)

    selection =
      select_balanced_batch(
        List.wrap(agent_out["proposals"] || []),
        existing_items,
        open_prs,
        retired_cooldown,
        cfg
      )

    markdown = to_string(agent_out["report_card_markdown"] || "")
    published_sha = maybe_publish_report_card(project, cycle, workspace, source_sha, markdown, cfg, opts)

    {:ok, card} =
      Board.record_report_card(%{
        cycle_id: cycle.id,
        project_id: project.id,
        source_sha: source_sha,
        published_sha: published_sha,
        summary: to_string(agent_out["summary"] || ""),
        ratings: normalize_ratings(agent_out["ratings"]),
        probe_results: probe_results,
        evidence_dir: evidence_dir,
        markdown: markdown
      })

    created = create_cycle_items(project, cycle, selection.selected, cfg)

    pass_count = Enum.count(probe_results, fn {_k, v} -> v["status"] == "passed" end)
    fail_count = map_size(probe_results) - pass_count
    rc_sec = max(DateTime.diff(now, cycle.started_at, :second), 0)
    deadline_at = DateTime.add(now, round(cfg.max_cycle_hours * 3600), :second)

    {:ok, updated_cycle} =
      Board.update_cycle(cycle, %{
        state: if(created == [], do: "completed", else: "executing"),
        execution_started_at: now,
        deadline_at: deadline_at,
        closed_at: if(created == [], do: now, else: nil),
        close_reason: if(created == [], do: "report card selected 0 work items", else: nil),
        metrics: %{
          "report_card_seconds" => rc_sec,
          "probe_pass_count" => pass_count,
          "probe_fail_count" => fail_count,
          "items_total" => length(created),
          "category_counts" => count_by_category(created)
        }
      })

    {:ok,
     %{
       cycle: updated_cycle,
       report_card: card,
       created: created,
       skipped: selection.skipped,
       published_sha: published_sha
     }}
  end

  defp create_cycle_items(project, cycle, selected_props, cfg) do
    Enum.flat_map(selected_props, fn prop ->
      score = parse_score(prop["composite_score"])
      category = normalize_category(prop["category"])
      caps = prop["required_capabilities"] |> List.wrap() |> Enum.filter(&(&1 in @hardware_capabilities)) |> Enum.uniq()
      complexity = if prop["complexity"] in ~w(routine standard complex exceptional), do: prop["complexity"], else: "standard"
      risk = if prop["risk"] in ~w(low normal high), do: prop["risk"], else: "normal"
      platform = if prop["platform"] in ~w(any linux macos windows), do: prop["platform"], else: "linux"

      case Board.create_work_item(%{
             project_id: project.id,
             cycle_id: cycle.id,
             category: category,
             title: String.slice(String.trim(to_string(prop["title"])), 0, 200),
             description: to_string(prop["description"] || ""),
             acceptance_criteria: to_string(prop["acceptance_criteria"] || ""),
             source: "research",
             state: "ready",
             complexity: complexity,
             risk: risk,
             platform: platform,
             required_capabilities: caps,
             priority_score: score,
             max_attempts: cfg.max_attempts,
             metadata: %{"touched_paths" => List.wrap(prop["touched_paths"] || []), "cycle_number" => cycle.cycle_number}
           }) do
        {:ok, item} ->
          _ =
            Board.record_scorecard(item, %{
              origin: "research",
              composite_score: score,
              rationale: to_string(prop["rationale"] || ""),
              evidence_refs: ["cycle-#{cycle.cycle_number}", category]
            })

          _ =
            Board.append_workpad(
              item,
              "Cycle ##{cycle.cycle_number} [#{category}] scored #{score}: #{prop["rationale"]}"
            )

          [item]

        {:error, _} ->
          []
      end
    end)
  end

  defp maybe_publish_report_card(project, cycle, workspace, source_sha, markdown, cfg, opts) do
    publisher = Keyword.get(opts, :publisher, &default_publish_report_card/6)

    if cfg.publish_to_main and String.trim(markdown) != "" do
      case publisher.(project, cycle, workspace, source_sha, markdown, cfg) do
        {:ok, sha} ->
          sha

        {:error, reason} ->
          Logger.warning("Skipping report card publish for #{project.id} cycle ##{cycle.cycle_number}: #{inspect(reason)}")
          nil
      end
    else
      nil
    end
  end

  defp default_publish_report_card(project, cycle, workspace, source_sha, markdown, cfg) do
    target = Path.join(workspace, cfg.publish_path)
    base = project.default_branch || "main"
    env = expand_probe_env(project, Path.dirname(target))

    with :ok <- File.mkdir_p(Path.dirname(target)),
         :ok <- File.write(target, String.trim_trailing(markdown) <> "\n"),
         :ok <- run_publish_check(workspace, cfg.publish_check_command, env),
         {:ok, {_, 0}} <- ProcessControl.run("git", ["add", cfg.publish_path], cd: workspace, timeout_ms: 15_000, stdin: :null) do
      case ProcessControl.run("git", ["diff", "--cached", "--quiet"], cd: workspace, timeout_ms: 15_000, stdin: :null) do
        {:ok, {_, 0}} ->
          {:ok, source_sha}

        _ ->
          commit_and_push_report_card(workspace, base, cycle, source_sha, env)
      end
    end
  end

  defp run_publish_check(_workspace, nil, _env), do: :ok
  defp run_publish_check(_workspace, "", _env), do: :ok

  defp run_publish_check(workspace, cmd, env) do
    case ProcessControl.run_shell(cmd, cd: workspace, env: env, timeout_ms: 120_000, retain_tail_bytes: 65_536, stdin: :null) do
      {:ok, {_, 0}} -> :ok
      {:ok, {out, code}} -> {:error, {:publish_check_failed, code, tail_excerpt(out, 400)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp commit_and_push_report_card(workspace, base, cycle, source_sha, env) do
    short_sha = String.slice(source_sha || "HEAD", 0, 9)
    msg = "docs(report-card): update Cycle ##{cycle.cycle_number} live assessment (#{short_sha})"

    with {:ok, {_, 0}} <-
           ProcessControl.run("git", ["commit", "-m", msg], cd: workspace, env: env, timeout_ms: 30_000, stdin: :null),
         {:ok, {_, 0}} <-
           ProcessControl.run_shell(
             "GIT_TERMINAL_PROMPT=0 git pull --rebase origin #{base} && git push origin HEAD:#{base}",
             cd: workspace,
             env: env,
             timeout_ms: 60_000,
             stdin: :null
           ) do
      {:ok, read_head_sha(workspace)}
    else
      other -> {:error, {:publish_push_failed, other}}
    end
  end

  # --- Portfolio Enforcement Helpers ---

  defp evaluate_proposal(prop, acc, cooldown_titles, cfg) do
    title = String.trim(to_string(prop["title"] || ""))
    norm = normalize_title(title)
    cat = normalize_category(prop["category"])
    cap = Map.get(cfg.category_caps, cat, cfg.max_per_category)
    paths = prop["touched_paths"] |> List.wrap() |> Enum.map(&normalize_path/1) |> Enum.reject(&(&1 == ""))
    re_scoped? = String.trim(to_string(prop["re_scoped_reason"] || "")) != ""

    cond do
      title == "" ->
        skip(acc, prop, "empty_title")

      MapSet.member?(acc.seen_titles, norm) ->
        skip(acc, prop, "duplicate_title")

      MapSet.member?(cooldown_titles, norm) and not re_scoped? ->
        skip(acc, prop, "retired_cooldown")

      Map.get(acc.cat_counts, cat, 0) >= cap ->
        skip(acc, prop, "category_cap_reached:#{cat}")

      Enum.any?(paths, &MapSet.member?(acc.used_paths, &1)) ->
        skip(acc, prop, "overlapping_touched_paths")

      true ->
        %{
          acc
          | selected: [Map.put(prop, "category", cat) | acc.selected],
            seen_titles: MapSet.put(acc.seen_titles, norm),
            used_paths: Enum.reduce(paths, acc.used_paths, &MapSet.put(&2, &1)),
            cat_counts: Map.update(acc.cat_counts, cat, 1, &(&1 + 1))
        }
    end
  end

  defp skip(acc, prop, reason) do
    %{acc | skipped: [%{title: prop["title"], category: prop["category"], reason: reason} | acc.skipped]}
  end

  # --- Prompt Construction ---

  defp build_report_card_prompt(
         project,
         cycle,
         workspace,
         source_sha,
         probe_results,
         existing_items,
         retired_cooldown,
         open_prs,
         prev_cycles,
         cfg
       ) do
    probes_md = format_probes_md(probe_results)
    prev_md = format_prev_cycles_md(prev_cycles)
    cooldown_md = format_cooldown_md(retired_cooldown)
    open_prs_md = format_open_prs_md(open_prs)
    recent_done_md = format_recent_done_md(existing_items)

    charter = read_excerpt(Path.join(workspace, "docs/charter.md"), 3_500)
    current_rc = read_excerpt(Path.join(workspace, cfg.publish_path), 4_000)
    roadmap = read_excerpt(Path.join(workspace, "docs/engine/performance-roadmap.md"), 3_000)
    bottlenecks = read_excerpt(Path.join(workspace, "docs/development/bottlenecks.md"), 3_000)
    focus_section = format_focus_section(cfg.focus)
    caps_md = format_category_caps_md(cfg)
    extra_docs_md = format_context_docs_md(workspace, cfg.context_docs)

    """
    You are the Crescendo v2 Live Report Card & Cycle Planning Agent for `#{project.name}` (`#{project.repo_slug}`, Cycle ##{cycle.cycle_number}, `main` SHA `#{source_sha || "HEAD"}`).
    #{focus_section}
    ## Mission & Strict Rules
    1. Assess the project's REAL release quality from the freshly executed Live Probes below (GPU/Vulkan, headless Sandbox renders, MCP/continuity rehearsals, performance benchmarks, scenarios, docs/contracts/graph lint, compiler warnings, ignored tests) alongside the charter, roadmap, bottlenecks, and extra context documents below.
    2. Produce an updated `report_card_markdown` for `#{cfg.publish_path}` that preserves its canonical structure, records the observed Cycle ##{cycle.cycle_number} SHA (`#{source_sha || "HEAD"}`), real probe outcomes, regressions/improvements, and open gaps. Do NOT invent measurements or link non-existent repo files (only link files that already exist in the repo!).
    3. Propose **up to #{cfg.batch_size + 2}** **FLAT, INDEPENDENT** engineering work items so the engine selects **up to #{cfg.batch_size}** high-impact items (quality and product impact beat hitting the ceiling—do NOT pad the batch with filler):
       - ZERO intra-cycle dependencies: every item must merge independently onto `main` in parallel.
       - DISJOINT file ownership: list concrete `touched_paths` for each item so no two items in this cycle touch the same files.
       - ENFORCED PORTFOLIO MIX across categories `#{inspect(@categories)}`:
         * Per-category caps: #{caps_md}
         * No single category may exceed **#{cfg.max_per_category}** items.
         * Prioritize real `red`/`yellow` release blockers, user-visible Sandbox release/approachability improvements, bar-raising showcase game upgrades (`showcase_games`), and measured active-play performance wins first.
       - IMPACT & ANTI-BUSYWORK BAR:
         * Do NOT propose serial single-variant micro-tests (e.g., one wrapped-edge variant per PR), repetitive error-message-only tweaks, or pure test-file splits unless directly unblocking a `red`/`yellow` criterion (batch related small fixes into one substantive change instead).
         * Limit pure measurement/investigation reports to at most 1 per cycle, and only when no actionable measured win is ready to implement.
       - COOLDOWN: do NOT re-propose any retired item listed in the Cooldown section unless you explicitly shrink/decompose its scope and explain why in `re_scoped_reason`.
       - Stay in READ-ONLY mode: make at most #{min(max(cfg.batch_size * 2, 16), 25)} focused file reads/greps to verify file paths and symbols, do NOT edit files or re-run cargo/builds (the live probes already ran!), and return ONLY valid JSON matching the schema.

    ## Live Probe Results (freshly executed on `#{source_sha || "HEAD"}`)
    #{probes_md}

    ## Prior Cycle Metrics & Outcomes
    #{prev_md}

    ## Retired / Timed-Out Items on 2-Cycle Cooldown (DO NOT BLINDLY RE-PROPOSE)
    #{cooldown_md}

    ## Open GitHub PRs (DO NOT DUPLICATE)
    #{open_prs_md}

    ## Recently Completed Items (DO NOT DUPLICATE)
    #{recent_done_md}

    ## Charter (`docs/charter.md`)
    #{charter}

    ## Current Report Card (`#{cfg.publish_path}`)
    #{current_rc}

    ## Performance Roadmap (`docs/engine/performance-roadmap.md` excerpt)
    #{roadmap}

    ## Bottlenecks (`docs/development/bottlenecks.md` excerpt)
    #{bottlenecks}#{extra_docs_md}
    """
  end

  defp format_probes_md(probes) when map_size(probes) == 0, do: "(no probes configured)"

  defp format_probes_md(probes) do
    probes
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map_join("\n\n", fn {name, res} ->
      """
      ### Probe `#{name}` — #{String.upcase(to_string(res["status"]))} (exit=#{inspect(res["exit_code"])}, #{res["duration_ms"]}ms)
      Log: `#{res["log_path"]}`
      ```
      #{String.slice(to_string(res["summary"] || ""), 0, 1_400)}
      ```
      """
      |> String.trim()
    end)
  end

  defp format_prev_cycles_md([]), do: "(first cycle)"

  defp format_prev_cycles_md(cycles) do
    Enum.map_join(cycles, "\n", fn c ->
      m = c.metrics || %{}

      "- Cycle ##{c.cycle_number} (`#{c.state}`): done=#{m["items_done"] || 0}/#{m["items_total"] || 0}, retired=#{m["items_retired"] || 0}, timed_out=#{m["items_timed_out"] || 0}, duration=#{m["duration_seconds"] || 0}s, categories=#{inspect(m["category_counts"] || %{})}"
    end)
  end

  defp format_cooldown_md([]), do: "(none)"

  defp format_cooldown_md(items) do
    Enum.map_join(items, "\n", fn i ->
      "- [#{i.key}] #{i.title} — retired: #{String.slice(to_string(i.retired_reason || "unknown"), 0, 180)}"
    end)
  end

  defp format_open_prs_md([]), do: "(none)"

  defp format_open_prs_md(prs) do
    prs |> Enum.take(20) |> Enum.map_join("\n", &"- ##{&1["number"]} #{&1["title"]}")
  end

  defp format_recent_done_md(items) do
    done = items |> Enum.filter(&(&1.state == "done")) |> Enum.take(25)
    if done == [], do: "(none)", else: Enum.map_join(done, "\n", &"- [#{&1.key}] (#{&1.category || "legacy"}) #{&1.title}")
  end

  # --- Utility Helpers ---

  defp fetch_open_prs(project, opts) do
    case Keyword.get(opts, :open_prs) do
      list when is_list(list) ->
        list

      nil ->
        if get_in(project.config_json || %{}, ["delivery_mode"]) == "local_branch" do
          []
        else
          case GitHubPR.list_open_prs(project.repo_slug) do
            {:ok, list} when is_list(list) -> list
            _ -> []
          end
        end
    end
  end

  defp read_head_sha(workspace) do
    case ProcessControl.run("git", ["rev-parse", "HEAD"], cd: workspace, timeout_ms: 5_000, stdin: :null) do
      {:ok, {out, 0}} -> String.trim(out)
      _ -> nil
    end
  end

  defp read_excerpt(path, max_bytes) do
    if File.regular?(path), do: path |> File.read!() |> String.slice(0, max_bytes), else: "(none)"
  rescue
    _ -> "(none)"
  end

  defp tail_excerpt(text, max_chars) do
    text |> to_string() |> String.trim() |> String.slice(-max_chars, max_chars)
  end

  defp normalize_category(cat) do
    s = to_string(cat || "")
    if s in @categories, do: s, else: "debt_cruft"
  end

  defp normalize_category_caps(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), clamp_int(v, 3, 0, 20)} end)
  end

  defp normalize_category_caps(_), do: %{}

  defp normalize_optional_string(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_string(_), do: nil

  defp normalize_context_docs(list) when is_list(list) do
    list
    |> Enum.flat_map(fn
      %{} = doc ->
        path = to_string(doc["path"] || doc[:path] || "") |> String.trim()
        label = to_string(doc["label"] || doc[:label] || path) |> String.trim()
        max_chars = clamp_int(doc["max_chars"] || doc[:max_chars], 3_000, 500, 12_000)
        if path != "", do: [%{path: path, label: label, max_chars: max_chars}], else: []

      path when is_binary(path) ->
        trimmed = String.trim(path)
        if trimmed != "", do: [%{path: trimmed, label: trimmed, max_chars: 3_000}], else: []

      _ ->
        []
    end)
  end

  defp normalize_context_docs(_), do: []

  defp format_focus_section(nil), do: ""

  defp format_focus_section(focus) do
    "\n    ## Project Focus & Strategic Priorities\n    #{focus}\n"
  end

  defp format_category_caps_md(cfg) do
    caps = cfg.category_caps || %{}

    if map_size(caps) == 0 do
      "none beyond default max (#{cfg.max_per_category})"
    else
      caps
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(", ", fn {cat, cap} -> "`#{cat}` <= #{cap}" end)
    end
  end

  defp format_context_docs_md(_workspace, []), do: ""

  defp format_context_docs_md(workspace, docs) do
    Enum.map_join(docs, "", fn %{path: path, label: label, max_chars: max_chars} ->
      excerpt = read_excerpt(Path.join(workspace, path), max_chars)
      "\n\n    ## #{label} (`#{path}`)\n    #{excerpt}"
    end)
  end

  defp normalize_title(t), do: t |> to_string() |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, " ") |> String.trim()
  defp normalize_path(p), do: p |> to_string() |> String.trim() |> String.trim_leading("./")
  defp sanitize_filename(name), do: name |> to_string() |> String.replace(~r/[^a-zA-Z0-9._-]+/, "_")

  defp parse_score(v) when is_number(v), do: min(5.0, max(1.0, v / 1))
  defp parse_score(_), do: 4.0

  defp clamp_int(v, _default, lo, hi) when is_integer(v), do: min(hi, max(lo, v))
  defp clamp_int(_, default, _lo, _hi), do: default

  defp parse_positive_float(v, _default) when is_number(v) and v > 0, do: v / 1
  defp parse_positive_float(_, default), do: default

  defp safe_quota_status do
    QuotaProbe.status()
  catch
    :exit, _ -> %{pool_states: %{}}
  end

  defp safe_record_spend(pool_id, micro) do
    QuotaProbe.record_spend(pool_id, micro)
  catch
    :exit, _ -> :ok
  end

  defp safe_record_rate_limit(pool_id) do
    QuotaProbe.record_rate_limit(pool_id)
  catch
    :exit, _ -> :ok
  end
end
