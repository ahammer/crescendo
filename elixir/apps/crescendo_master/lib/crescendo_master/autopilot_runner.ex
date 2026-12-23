defmodule CrescendoMaster.AutopilotRunner do
  @moduledoc """
  Autonomous v2 Autopilot research runner.

  Periodically inspects enabled repositories (`AGENTS.md`, `docs/charter.md`,
  `.crescendo/autopilot/guidelines.md` and `tasks/*.md`, open GitHub PRs, and
  existing Master board items) using the primary `$200` AGY pool in read-only mode,
  then files deduplicated scored proposals directly into Master's native SQLite
  `inbox`. Proposals clearing `project.auto_promote_min_score` (and non-high risk)
  promote automatically to `ready`.
  """

  require Logger

  alias CrescendoCore.Runtime.{ProcessControl, Provider}
  alias CrescendoMaster.{Autopilot, Board, GitHubPR, QuotaProbe}
  alias CrescendoMaster.Routing.{PolicyState, Resolver}
  alias CrescendoMaster.Schema.Project

  @hardware_capabilities ~w(gpu vulkan metal xcode msvc dx12 docker)

  @proposal_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["summary", "proposals"],
    "properties" => %{
      "summary" => %{"type" => "string"},
      "proposals" => %{
        "type" => "array",
        "items" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => [
            "title",
            "description",
            "acceptance_criteria",
            "complexity",
            "risk",
            "platform",
            "required_capabilities",
            "composite_score",
            "rationale"
          ],
          "properties" => %{
            "title" => %{"type" => "string"},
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
            "rationale" => %{"type" => "string"}
          }
        }
      }
    }
  }

  @doc "Returns true iff `project` has autopilot enabled, is under its active cap, and its interval is due."
  @spec due?(Project.t(), Path.t(), keyword()) :: boolean()
  def due?(%Project{} = project, state_root, opts \\ []) do
    cfg = autopilot_cfg(project)

    if cfg.enabled do
      now = Keyword.get(opts, :now, DateTime.utc_now())
      active_leases = Keyword.get(opts, :project_active_leases, 0)
      active_items = count_active_items(project.id)
      last_run = read_last_run(state_root, project.id)
      when_ok? = cfg.when_mode == "anytime" or active_leases == 0
      under_cap? = active_items < cfg.max_active_items
      interval_ok? = is_nil(last_run) or DateTime.diff(now, last_run, :second) >= cfg.every_seconds

      when_ok? and under_cap? and interval_ok?
    else
      false
    end
  end

  @doc "Runs an Autopilot research scan for `project`, filing deduplicated scored proposals into Master's board."
  @spec run_for_project(Project.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_for_project(%Project{} = project, opts \\ []) do
    cfg = autopilot_cfg(project)
    state_root = Keyword.get(opts, :state_root, Application.get_env(:crescendo_master, :state_root, System.tmp_dir!()))
    workspace = resolve_research_workspace(project, state_root, opts)
    existing_items = Board.list_work_items(project_id: project.id, limit: 100)
    open_prs = fetch_open_prs(project, opts)
    prompt = build_research_prompt(project, workspace, cfg, existing_items, open_prs)
    runner = Keyword.get(opts, :runner, &default_runner/3)

    case runner.(project, workspace, prompt) do
      {:ok, %{"proposals" => proposals} = output} when is_list(proposals) ->
        _ = write_last_run(state_root, project.id, DateTime.utc_now())
        filed = file_proposals(project, proposals, existing_items, cfg.max_proposals_per_run)

        {:ok,
         %{
           project_id: project.id,
           summary: output["summary"] || "",
           proposed: length(proposals),
           created: Enum.map(filed.created, &%{key: &1.key, title: &1.title, state: &1.state, score: &1.priority_score}),
           promoted: Enum.count(filed.created, &(&1.state == "ready")),
           skipped_duplicates: filed.skipped
         }}

      {:ok, other} ->
        _ = write_last_run(state_root, project.id, DateTime.utc_now())
        {:error, {:unexpected_autopilot_output, other}}

      {:error, reason} ->
        # Short 5-minute retry backoff instead of waiting the full autopilot interval on transient failures
        retry_ts = DateTime.add(DateTime.utc_now(), -(cfg.every_seconds - 300), :second)
        _ = write_last_run(state_root, project.id, retry_ts)
        {:error, reason}
    end
  end

  defp default_runner(%Project{} = project, workspace, prompt) do
    quota_status = safe_quota_status()
    state_root = Application.get_env(:crescendo_master, :state_root, System.tmp_dir!())
    gain = PolicyState.gain_status(state_root).gain
    frontier? = PolicyState.frontier_status(state_root).enabled
    profile = %{"complexity" => "standard", "risk" => "low"}

    with {:ok, route} <-
           Resolver.resolve(profile, :research, {project.id, :autopilot},
             gain: gain,
             frontier_enabled: frontier?,
             pool_states: quota_status.pool_states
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
        case mod.run_turn(session, prompt, json_schema: @proposal_schema, timeout_ms: 300_000) do
          {:ok, %{status: :ok, structured_output: %{} = out} = res, _} ->
            if res.cost_usd_micro > 0, do: safe_record_spend(route.pool_id, res.cost_usd_micro)
            {:ok, out}

          {:ok, %{status: status, error: err}, _} ->
            if status == :rate_limited, do: safe_record_rate_limit(route.pool_id)
            {:error, {:autopilot_turn_failed, route.provider, status, err}}

          {:error, reason} ->
            {:error, reason}
        end
      after
        mod.stop_session(session)
      end
    end
  end

  defp file_proposals(project, proposals, existing_items, max_proposals) do
    existing_titles = MapSet.new(existing_items, &normalize_title(&1.title))

    proposals
    |> Enum.take(max_proposals)
    |> Enum.reduce(%{created: [], skipped: 0, seen: existing_titles}, fn prop, acc ->
      title = String.trim(to_string(prop["title"] || ""))
      norm = normalize_title(title)

      if title == "" or MapSet.member?(acc.seen, norm) do
        %{acc | skipped: acc.skipped + 1}
      else
        case create_scored_proposal(project, prop) do
          {:ok, item} ->
            %{acc | created: acc.created ++ [item], seen: MapSet.put(acc.seen, norm)}

          {:error, reason} ->
            Logger.warning("Failed to file autopilot proposal #{inspect(title)}: #{inspect(reason)}")
            acc
        end
      end
    end)
  end

  defp create_scored_proposal(project, prop) do
    score = clamp_score(prop["composite_score"] || 3.5)
    caps = prop["required_capabilities"] |> List.wrap() |> Enum.filter(&(&1 in @hardware_capabilities)) |> Enum.uniq()
    complexity = if prop["complexity"] in ~w(routine standard complex exceptional), do: prop["complexity"], else: "standard"
    risk = if prop["risk"] in ~w(low normal high), do: prop["risk"], else: "normal"
    platform = if prop["platform"] in ~w(any linux macos windows), do: prop["platform"], else: "linux"

    with {:ok, item} <-
           Board.create_work_item(%{
             project_id: project.id,
             title: String.slice(String.trim(to_string(prop["title"])), 0, 200),
             description: to_string(prop["description"] || ""),
             acceptance_criteria: to_string(prop["acceptance_criteria"] || ""),
             source: "research",
             state: "inbox",
             complexity: complexity,
             risk: risk,
             platform: platform,
             required_capabilities: caps,
             priority_score: score
           }),
         {:ok, %{work_item: updated, promoted: promoted?}} <-
           Board.record_scorecard(item, %{
             origin: "research",
             composite_score: score,
             rationale: to_string(prop["rationale"] || ""),
             dimensions: %{"autopilot_score" => score}
           }) do
      note =
        if promoted?,
          do: "Autopilot scored #{score} (>= #{project.auto_promote_min_score}) and auto-promoted to ready: #{prop["rationale"]}",
          else: "Autopilot scored #{score} (< #{project.auto_promote_min_score}); held in inbox: #{prop["rationale"]}"

      _ = Board.append_workpad(updated, note)
      {:ok, updated}
    end
  end

  defp build_research_prompt(%Project{} = project, workspace, cfg, existing_items, open_prs) do
    autopilot_dir = Path.join(workspace, ".crescendo/autopilot")

    task_focus =
      case Autopilot.load_dir(autopilot_dir) do
        {:ok, %{tasks: tasks}} -> Enum.map_join(tasks, "\n", &"- #{&1.name}: #{&1.focus}")
        _ -> ""
      end

    recent_commits = read_recent_commits(workspace)
    charter_excerpt = read_file_excerpt(Path.join(workspace, "docs/charter.md"), 3_500)
    report_card_excerpt = read_file_excerpt(Path.join(workspace, "docs/project-report-card.md"), 3_500)

    existing_md =
      existing_items
      |> Enum.take(30)
      |> Enum.map_join("\n", &"- [#{&1.key}] (#{&1.state}) #{&1.title}")

    prs_md =
      open_prs
      |> Enum.take(20)
      |> Enum.map_join("\n", &"- ##{&1["number"]} (#{&1["headRefName"]}) #{&1["title"]}")

    """
    You are the Crescendo v2 Autonomous Research & Scorecard Agent for project `#{project.name}` (`#{project.repo_slug}`, default branch `#{project.default_branch}`).

    ## Strict Budget & Crescendo v2 Rules
    - You are running in READ-ONLY research mode. Do NOT edit files, do NOT run `cargo`/builds, do NOT spawn subagents, and do NOT create GitHub Issues or labels.
    - Stay fast and bounded: make at most 6 focused file reads/greps and return your JSON within 90 seconds.
    - Do NOT read legacy Symphony v1 runbooks (`WORKFLOW.md`, `docs/development/symphony.md`, `docs/development/validation.md`, `.crescendo/autopilot/tasks/scorecard.md`); Crescendo v2 handles intake, verification, and PR review natively.
    - Select at most #{cfg.max_proposals_per_run} concrete, well-scoped, high-value engineering tasks verified directly in current source files that a single delivery agent can implement cleanly, test with focused `cargo test` / `cargo xtask ci worker` on Linux, and open as a clean GitHub PR.
    - Prefer concrete defects, bottlenecks, missing tests, diagnostics, compiler/tooling speedups, or bounded engine/Sandbox improvements grounded in actual file paths and symbols you read.
    - NEVER duplicate any existing open PR or work item listed below.
    - Score honestly on a 1.0–5.0 scale (items scoring >= #{project.auto_promote_min_score} with risk != high auto-promote to ready for autonomous delivery).
    - `required_capabilities` MUST only include hardware/OS-toolchain tags from #{inspect(@hardware_capabilities)} when strictly required (use `[]` for ordinary CPU/code/test work).
    - Return ONLY JSON matching the schema.

    ## Project Autopilot Focus
    #{if task_focus == "", do: "Improve engine quality, reliability, performance, diagnostics, tests, and tooling.", else: task_focus}

    ## Recent Commits on `#{project.default_branch}`
    #{if recent_commits == "", do: "(unavailable)", else: recent_commits}

    ## Charter Excerpt (`docs/charter.md`)
    #{if charter_excerpt == "", do: "(none)", else: charter_excerpt}

    ## Project Report Card Excerpt (`docs/project-report-card.md`)
    #{if report_card_excerpt == "", do: "(none)", else: report_card_excerpt}

    ## Existing Open GitHub PRs (DO NOT DUPLICATE)
    #{if prs_md == "", do: "(none)", else: prs_md}

    ## Existing Crescendo Board Items (DO NOT DUPLICATE)
    #{if existing_md == "", do: "(none)", else: existing_md}
    """
  end

  defp read_recent_commits(workspace) do
    case ProcessControl.run("git", ["log", "-n", "15", "--oneline"], cd: workspace, timeout_ms: 5_000, stdin: :null) do
      {:ok, {out, 0}} -> String.trim(out)
      _ -> ""
    end
  end

  defp read_file_excerpt(path, max_bytes) do
    if File.regular?(path) do
      path |> File.read!() |> String.slice(0, max_bytes)
    else
      ""
    end
  rescue
    _ -> ""
  end

  defp resolve_research_workspace(%Project{} = project, state_root, opts) do
    case Keyword.get(opts, :workspace) do
      ws when is_binary(ws) ->
        ws

      nil ->
        local = get_in(project.config_json || %{}, ["local_repo_path"])

        if is_binary(local) and File.dir?(local) do
          local
        else
          Path.join([state_root, "research", project.id])
          |> tap(&File.mkdir_p!/1)
        end
    end
  end

  defp fetch_open_prs(%Project{} = project, opts) do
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

  defp count_active_items(project_id) do
    Board.list_work_items(project_id: project_id, limit: 100)
    |> Enum.count(&(&1.state in ["ready", "in_progress", "verifying"]))
  end

  defp autopilot_cfg(%Project{config_json: cfg}) do
    raw = get_in(cfg || %{}, ["autopilot"]) || %{}

    %{
      enabled: raw["enabled"] == true,
      every_seconds: Autopilot.parse_interval(raw["every"] || "30m"),
      when_mode: to_string(raw["when"] || "idle"),
      max_active_items: raw["max_active_items"] || 2,
      max_proposals_per_run: raw["max_proposals_per_run"] || 2
    }
  end

  defp read_last_run(state_root, project_id) do
    path = Path.join(state_root, "autopilot_state.json")

    with {:ok, raw} <- File.read(path),
         {:ok, map} <- Jason.decode(raw),
         iso when is_binary(iso) <- Map.get(map, project_id),
         {:ok, dt, _} <- DateTime.from_iso8601(iso) do
      dt
    else
      _ -> nil
    end
  end

  defp write_last_run(state_root, project_id, %DateTime{} = dt) do
    path = Path.join(state_root, "autopilot_state.json")
    File.mkdir_p!(state_root)

    current =
      case File.read(path) do
        {:ok, raw} ->
          case Jason.decode(raw) do
            {:ok, %{} = m} -> m
            _ -> %{}
          end

        _ ->
          %{}
      end

    updated = Map.put(current, project_id, DateTime.to_iso8601(DateTime.truncate(dt, :second)))
    File.write(path, Jason.encode!(updated, pretty: true))
  end

  defp normalize_title(t) do
    t |> to_string() |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, " ") |> String.trim()
  end

  defp clamp_score(v) when is_number(v), do: v |> max(1.0) |> min(5.0) |> Float.round(2)
  defp clamp_score(_), do: 3.5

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
