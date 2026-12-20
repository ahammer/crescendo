defmodule CrescendoMaster.Board do
  @moduledoc """
  Master-owned native Work Item & Scorecard tracker backed by SQLite (WAL + FTS5).

  Implements two-lane intake:
  - Operator-created items (`source: "operator"`) default to `state: "ready"`.
  - Autonomous research/retrospective items default to `state: "inbox"` and auto-promote
    to `"ready"` when a recorded scorecard clears the project's `auto_promote_min_score`
    (for non-high-risk items) or upon operator approval via MCP.
  """

  import Ecto.Query

  alias CrescendoMaster.Repo

  alias CrescendoMaster.Schema.{
    Artifact,
    CouncilBallot,
    CouncilSession,
    Cycle,
    ProgressSample,
    Project,
    QuotaSnapshot,
    ReportCard,
    Review,
    Run,
    Scorecard,
    VerificationMatrix,
    VerificationResult,
    WorkItem,
    WorkItemDependency
  }

  # --- Projects ---

  @doc "Upserts a project definition from `crescendo.yml` into SQLite."
  @spec upsert_project(map()) :: {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def upsert_project(attrs) when is_map(attrs) do
    id = attrs[:id] || attrs["id"]

    case Repo.get(Project, id) do
      nil -> %Project{} |> Project.changeset(attrs) |> Repo.insert()
      existing -> existing |> Project.changeset(attrs) |> Repo.update()
    end
  end

  @doc "Lists all projects ordered by id."
  @spec list_projects(keyword()) :: [Project.t()]
  def list_projects(opts \\ []) do
    enabled_only = Keyword.get(opts, :enabled_only, false)

    query = from(p in Project, order_by: [asc: p.id])
    query = if enabled_only, do: from(p in query, where: p.enabled == true), else: query
    Repo.all(query)
  end

  @doc "Fetches a project by id."
  @spec get_project(String.t()) :: Project.t() | nil
  def get_project(id) when is_binary(id), do: Repo.get(Project, id)

  # --- Work Items (Two-Lane Intake) ---

  @doc "Creates a native work item with auto-generated `CR-<n>` key and two-lane default state."
  @spec create_work_item(map()) :: {:ok, WorkItem.t()} | {:error, term()}
  def create_work_item(attrs) when is_map(attrs) do
    source = to_string(attrs[:source] || attrs["source"] || "operator")
    default_state = if source == "operator", do: "ready", else: "inbox"
    state = to_string(attrs[:state] || attrs["state"] || default_state)
    depends_on = attrs[:depends_on] || attrs["depends_on"] || []

    Repo.transaction(fn ->
      key = attrs[:key] || attrs["key"] || next_work_item_key()

      params =
        attrs
        |> normalize_keys()
        |> Map.put("key", key)
        |> Map.put("source", source)
        |> Map.put("state", state)

      case %WorkItem{} |> WorkItem.changeset(params) |> Repo.insert() do
        {:ok, item} ->
          attach_initial_dependencies!(item, depends_on)
          item

        {:error, cs} ->
          Repo.rollback(cs)
      end
    end)
  end

  @doc "Fetches a work item by numeric id or string key (`CR-42`), preloading associations if requested."
  @spec get_work_item(String.t() | integer(), keyword()) :: WorkItem.t() | nil
  def get_work_item(id_or_key, opts \\ [])

  def get_work_item(id, opts) when is_integer(id) do
    WorkItem |> Repo.get(id) |> maybe_preload(opts)
  end

  def get_work_item(key, opts) when is_binary(key) do
    case Integer.parse(key) do
      {num, ""} -> get_work_item(num, opts)
      _ -> WorkItem |> Repo.get_by(key: String.upcase(String.trim(key))) |> maybe_preload(opts)
    end
  end

  @doc "Lists work items with optional project, state, platform, search (FTS5), and limit filters."
  @spec list_work_items(keyword()) :: [WorkItem.t()]
  def list_work_items(opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)
    search = Keyword.get(opts, :search)

    base =
      from(w in WorkItem,
        order_by: [desc: w.priority_score, asc: w.inserted_at],
        limit: ^limit
      )

    base
    |> filter_opt(:project_id, Keyword.get(opts, :project_id))
    |> filter_opt(:state, Keyword.get(opts, :state))
    |> filter_opt(:platform, Keyword.get(opts, :platform))
    |> filter_search(search)
    |> Repo.all()
  end

  @doc "Updates a work item's fields."
  @spec update_work_item(WorkItem.t(), map()) :: {:ok, WorkItem.t()} | {:error, Ecto.Changeset.t()}
  def update_work_item(%WorkItem{} = item, attrs) when is_map(attrs) do
    item |> WorkItem.changeset(normalize_keys(attrs)) |> Repo.update()
  end

  @doc "Appends a timestamped entry to a work item's workpad."
  @spec append_workpad(WorkItem.t(), String.t()) :: {:ok, WorkItem.t()} | {:error, Ecto.Changeset.t()}
  def append_workpad(%WorkItem{} = item, note) when is_binary(note) do
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    updated = String.trim_leading((item.workpad || "") <> "\n[#{ts}] " <> String.trim(note))
    update_work_item(item, %{workpad: updated})
  end

  # --- DAG Dependencies ---

  @doc "Adds a dependency edge (`work_item` depends on `depends_on`), rejecting cycles."
  @spec add_dependency(WorkItem.t(), WorkItem.t()) :: {:ok, WorkItemDependency.t()} | {:error, term()}
  def add_dependency(%WorkItem{id: same}, %WorkItem{id: same}), do: {:error, :dependency_cycle}

  def add_dependency(%WorkItem{id: child_id}, %WorkItem{id: parent_id}) do
    if reaches?(parent_id, child_id, %{}) do
      {:error, :dependency_cycle}
    else
      %WorkItemDependency{}
      |> WorkItemDependency.changeset(%{work_item_id: child_id, depends_on_id: parent_id})
      |> Repo.insert()
    end
  end

  @doc "Returns true iff every dependency of `work_item` is in state `\"done\"`."
  @spec dependencies_met?(WorkItem.t()) :: boolean()
  def dependencies_met?(%WorkItem{id: id}) do
    unmet_count =
      from(d in WorkItemDependency,
        join: dep in WorkItem,
        on: dep.id == d.depends_on_id,
        where: d.work_item_id == ^id and dep.state != "done",
        select: count(d.id)
      )
      |> Repo.one()

    unmet_count == 0
  end

  @doc "Returns `ready` work items for a project whose DAG dependencies are all `done`, ordered by priority."
  @spec dispatchable_items(String.t(), pos_integer()) :: [WorkItem.t()]
  def dispatchable_items(project_id, limit \\ 20) when is_binary(project_id) do
    candidates =
      from(w in WorkItem,
        where: w.project_id == ^project_id and w.state == "ready",
        order_by: [desc: w.priority_score, asc: w.inserted_at],
        limit: ^(limit * 2)
      )
      |> Repo.all()

    candidates
    |> Enum.filter(&dependencies_met?/1)
    |> Enum.take(limit)
  end

  # --- Scorecards & Inbox Governance ---

  @doc """
  Records a structured scorecard for a work item, updates its `priority_score`,
  and auto-promotes `inbox` items to `ready` if their composite score clears the
  project's `auto_promote_min_score` (and risk is not `"high"`).
  """
  @spec record_scorecard(WorkItem.t(), map()) ::
          {:ok, %{scorecard: Scorecard.t(), work_item: WorkItem.t(), promoted: boolean()}} | {:error, term()}
  def record_scorecard(%WorkItem{} = item, attrs) when is_map(attrs) do
    params = attrs |> normalize_keys() |> Map.put("work_item_id", item.id)

    Repo.transaction(fn ->
      case %Scorecard{} |> Scorecard.changeset(params) |> Repo.insert() do
        {:ok, card} ->
          project = Repo.get(Project, item.project_id)
          threshold = (project && project.auto_promote_min_score) || 4.0

          auto_promote? =
            item.state in ["inbox", "triaging"] and
              card.composite_score >= threshold and
              item.risk != "high"

          next_state = if auto_promote?, do: "ready", else: item.state

          {:ok, updated} =
            update_work_item(item, %{
              priority_score: card.composite_score,
              state: next_state
            })

          %{scorecard: card, work_item: updated, promoted: auto_promote?}

        {:error, cs} ->
          Repo.rollback(cs)
      end
    end)
  end

  @doc "Operator approval of an inbox proposal, promoting it to `ready`."
  @spec approve_inbox_item(WorkItem.t()) :: {:ok, WorkItem.t()} | {:error, term()}
  def approve_inbox_item(%WorkItem{state: state} = item) when state in ["inbox", "triaging"] do
    update_work_item(item, %{state: "ready"})
  end

  def approve_inbox_item(%WorkItem{state: state}), do: {:error, {:not_in_inbox, state}}

  @doc "Operator rejection/retirement of an inbox or queued item."
  @spec reject_inbox_item(WorkItem.t(), String.t()) :: {:ok, WorkItem.t()} | {:error, term()}
  def reject_inbox_item(%WorkItem{} = item, reason \\ "rejected_by_operator") do
    update_work_item(item, %{state: "retired", retired_reason: reason})
  end

  # --- Runs, Council, Matrices, Reviews & Quotas ---

  @doc "Creates a new execution Run record."
  @spec create_run(map()) :: {:ok, Run.t()} | {:error, Ecto.Changeset.t()}
  def create_run(attrs) when is_map(attrs) do
    params =
      attrs
      |> normalize_keys()
      |> Map.put_new("run_uid", "run_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower))
      |> Map.put_new("started_at", DateTime.utc_now())

    %Run{} |> Run.changeset(params) |> Repo.insert()
  end

  @doc "Marks a run completed/failed with usage & artifact metadata."
  @spec finish_run(Run.t(), map()) :: {:ok, Run.t()} | {:error, Ecto.Changeset.t()}
  def finish_run(%Run{} = run, attrs) when is_map(attrs) do
    params =
      attrs
      |> normalize_keys()
      |> Map.put_new("finished_at", DateTime.utc_now())

    run |> Run.changeset(params) |> Repo.update()
  end

  @doc "Persists a Council session together with all panelist ballots."
  @spec record_council_session(map(), [map()]) :: {:ok, CouncilSession.t()} | {:error, term()}
  def record_council_session(session_attrs, ballot_attrs_list) when is_map(session_attrs) and is_list(ballot_attrs_list) do
    Repo.transaction(fn ->
      case %CouncilSession{} |> CouncilSession.changeset(normalize_keys(session_attrs)) |> Repo.insert() do
        {:ok, session} ->
          ballots =
            Enum.map(ballot_attrs_list, fn b ->
              params = b |> normalize_keys() |> Map.put("council_session_id", session.id)
              {:ok, inserted} = %CouncilBallot{} |> CouncilBallot.changeset(params) |> Repo.insert()
              inserted
            end)

          %{session | ballots: ballots}

        {:error, cs} ->
          Repo.rollback(cs)
      end
    end)
  end

  @doc "Persists a cross-platform VerificationMatrix and its per-OS results."
  @spec record_verification_matrix(map(), [map()]) :: {:ok, VerificationMatrix.t()} | {:error, term()}
  def record_verification_matrix(matrix_attrs, result_attrs_list) do
    Repo.transaction(fn ->
      case %VerificationMatrix{} |> VerificationMatrix.changeset(normalize_keys(matrix_attrs)) |> Repo.insert() do
        {:ok, matrix} ->
          results =
            Enum.map(result_attrs_list, fn r ->
              params = r |> normalize_keys() |> Map.put("matrix_id", matrix.id)
              {:ok, inserted} = %VerificationResult{} |> VerificationResult.changeset(params) |> Repo.insert()
              inserted
            end)

          %{matrix | results: results}

        {:error, cs} ->
          Repo.rollback(cs)
      end
    end)
  end

  @doc "Persists a PR Review record."
  @spec record_review(map()) :: {:ok, Review.t()} | {:error, Ecto.Changeset.t()}
  def record_review(attrs) when is_map(attrs) do
    %Review{} |> Review.changeset(normalize_keys(attrs)) |> Repo.insert()
  end

  @doc "Lists all recorded reviews for a work item and exact PR head SHA in chronological order."
  @spec list_reviews_for_sha(integer(), String.t()) :: [Review.t()]
  def list_reviews_for_sha(work_item_id, pr_head_sha) when is_integer(work_item_id) and is_binary(pr_head_sha) do
    from(r in Review,
      where: r.work_item_id == ^work_item_id and r.pr_head_sha == ^pr_head_sha,
      order_by: [asc: r.id]
    )
    |> Repo.all()
  end

  @doc "Returns the latest passed VerificationMatrix (with results preloaded) for an exact PR head SHA, or nil."
  @spec latest_passed_matrix_for_sha(integer(), String.t()) :: VerificationMatrix.t() | nil
  def latest_passed_matrix_for_sha(work_item_id, pr_head_sha)
      when is_integer(work_item_id) and is_binary(pr_head_sha) do
    from(m in VerificationMatrix,
      where: m.work_item_id == ^work_item_id and m.pr_head_sha == ^pr_head_sha and m.status == "passed",
      order_by: [desc: m.id],
      limit: 1,
      preload: [:results]
    )
    |> Repo.one()
    |> case do
      %VerificationMatrix{results: results} = m when is_list(results) ->
        if Enum.any?(results, &(&1.status in ["failed", "error"])), do: nil, else: m

      _ ->
        nil
    end
  end

  @doc "Persists a QuotaSnapshot row for historical pacing & observability."
  @spec record_quota_snapshot(CrescendoCore.Quota.PoolSnapshot.t()) :: {:ok, QuotaSnapshot.t()} | {:error, Ecto.Changeset.t()}
  def record_quota_snapshot(%CrescendoCore.Quota.PoolSnapshot{} = snap) do
    windows_map =
      Map.new(snap.windows, fn {k, w} ->
        {k,
         %{
           "name" => w.name,
           "used_percent" => w.used_percent,
           "remaining_percent" => w.remaining_percent,
           "window_minutes" => w.window_minutes,
           "resets_at" => w.resets_at
         }}
      end)

    %QuotaSnapshot{}
    |> QuotaSnapshot.changeset(%{
      pool_id: snap.pool_id,
      provider: Atom.to_string(snap.provider),
      plan: snap.plan,
      windows: windows_map,
      observed_at: snap.observed_at
    })
    |> Repo.insert()
  end

  @doc "Computes cycle analytics across projects, providers, reviews, and OS matrices."
  @spec cycle_summary(keyword()) :: map()
  def cycle_summary(opts \\ []) do
    hours = Keyword.get(opts, :hours, 24)
    since = DateTime.add(DateTime.utc_now(), -hours * 3600, :second)

    state_counts =
      from(w in WorkItem, group_by: w.state, select: {w.state, count(w.id)})
      |> Repo.all()
      |> Map.new()

    runs = from(r in Run, where: r.started_at >= ^since) |> Repo.all()
    reviews = from(rev in Review, where: rev.inserted_at >= ^since) |> Repo.all()
    matrix_results = from(vr in VerificationResult, where: vr.inserted_at >= ^since) |> Repo.all()

    by_provider =
      runs
      |> Enum.group_by(& &1.provider)
      |> Map.new(fn {prov, list} ->
        {prov,
         %{
           runs: length(list),
           ok: Enum.count(list, &(&1.status == "ok")),
           tokens: Enum.sum(Enum.map(list, &(&1.input_tokens + &1.output_tokens))),
           estimated_cost_usd: Float.round(Enum.sum(Enum.map(list, & &1.estimated_cost_usd_micro)) / 1_000_000, 4)
         }}
      end)

    by_os =
      matrix_results
      |> Enum.group_by(& &1.platform)
      |> Map.new(fn {os, list} ->
        {os,
         %{
           passed: Enum.count(list, &(&1.status == "passed")),
           failed: Enum.count(list, &(&1.status == "failed")),
           skipped_offline: Enum.count(list, &(&1.status == "skipped_offline"))
         }}
      end)

    %{
      window_hours: hours,
      work_item_states: state_counts,
      runs_total: length(runs),
      by_provider: by_provider,
      by_model: model_cost_breakdown(hours: hours),
      reviews: %{
        total: length(reviews),
        approved: Enum.count(reviews, &(&1.verdict == "approve")),
        changes_requested: Enum.count(reviews, &(&1.verdict == "request_changes")),
        blocked: Enum.count(reviews, &(&1.verdict == "block")),
        distinct_family_count: Enum.count(reviews, & &1.distinct_family)
      },
      os_matrix: by_os
    }
  end

  @doc """
  Computes per-model cost, token efficiency, latency, and cost-per-landed-task metrics
  across recent runs and completed work items.
  """
  @spec model_cost_breakdown(keyword()) :: [map()]
  def model_cost_breakdown(opts \\ []) do
    hours = Keyword.get(opts, :hours, 24)
    since = DateTime.add(DateTime.utc_now(), -hours * 3600, :second)

    runs = from(r in Run, where: r.started_at >= ^since) |> Repo.all()

    landed_by_model =
      from(w in WorkItem,
        where: w.state == "done" and w.updated_at >= ^since and not is_nil(w.author_model),
        group_by: [w.author_provider, w.author_model],
        select: {{w.author_provider, w.author_model}, count(w.id)}
      )
      |> Repo.all()
      |> Map.new()

    runs
    |> Enum.group_by(fn r -> {r.provider || "unknown", r.model || "unknown"} end)
    |> Enum.map(fn {{prov, model}, list} ->
      count = length(list)
      ok = Enum.count(list, &(&1.status == "ok"))
      delivery_list = Enum.filter(list, &(&1.role in ["delivery", "escalation"]))
      review_count = Enum.count(list, &(&1.role == "reviewer"))
      tokens = Enum.sum(Enum.map(list, &(&1.input_tokens + &1.output_tokens)))
      total_cost_micro = Enum.sum(Enum.map(list, & &1.estimated_cost_usd_micro))
      delivery_cost_micro = Enum.sum(Enum.map(delivery_list, & &1.estimated_cost_usd_micro))
      tasks_landed = Map.get(landed_by_model, {prov, model}, 0)

      durations =
        for r <- list, r.started_at != nil and r.finished_at != nil do
          max(DateTime.diff(r.finished_at, r.started_at, :second), 0)
        end

      avg_duration_sec =
        if durations == [], do: 0.0, else: Float.round(Enum.sum(durations) / length(durations), 1)

      total_cost_usd = Float.round(total_cost_micro / 1_000_000, 4)
      delivery_cost_usd = Float.round(delivery_cost_micro / 1_000_000, 4)

      %{
        provider: prov,
        model: model,
        runs: count,
        ok_runs: ok,
        success_rate_pct: Float.round(ok * 100.0 / max(count, 1), 1),
        delivery_runs: length(delivery_list),
        review_runs: review_count,
        tasks_landed: tasks_landed,
        avg_duration_sec: avg_duration_sec,
        tokens: tokens,
        tokens_per_run: div(tokens, max(count, 1)),
        total_cost_usd: total_cost_usd,
        cost_per_run_usd: Float.round(total_cost_micro / max(count, 1) / 1_000_000, 4),
        delivery_cost_usd: delivery_cost_usd,
        cost_per_landed_task_usd: if(tasks_landed > 0, do: Float.round(delivery_cost_micro / tasks_landed / 1_000_000, 4), else: nil)
      }
    end)
    |> Enum.sort_by(&{-&1.tasks_landed, -&1.runs, &1.model})
  end

  # --- Helpers ---

  defp next_work_item_key do
    max_id = Repo.one(from(w in WorkItem, select: max(w.id))) || 0
    "CR-#{max_id + 1}"
  end

  # --- Cycles & Report Cards ---

  @doc "Returns the currently active (`report_card` or `executing`) cycle for `project_id`, if any."
  @spec active_cycle(String.t()) :: Cycle.t() | nil
  def active_cycle(project_id) when is_binary(project_id) do
    from(c in Cycle,
      where: c.project_id == ^project_id and c.state in ["report_card", "executing"],
      order_by: [desc: c.cycle_number],
      limit: 1,
      preload: [:report_card]
    )
    |> Repo.one()
  end

  @doc "Starts a new sequential cycle for `project_id` in state `report_card`."
  @spec start_cycle(String.t(), map()) :: {:ok, Cycle.t()} | {:error, Ecto.Changeset.t()}
  def start_cycle(project_id, attrs \\ %{}) when is_binary(project_id) and is_map(attrs) do
    max_num =
      from(c in Cycle, where: c.project_id == ^project_id, select: max(c.cycle_number))
      |> Repo.one() || 0

    params =
      attrs
      |> normalize_keys()
      |> Map.put("project_id", project_id)
      |> Map.put("cycle_number", max_num + 1)
      |> Map.put_new("state", "report_card")
      |> Map.put_new("started_at", DateTime.utc_now())

    %Cycle{} |> Cycle.changeset(params) |> Repo.insert()
  end

  @doc "Updates a cycle's state, deadline, close reason, or persisted metrics."
  @spec update_cycle(Cycle.t(), map()) :: {:ok, Cycle.t()} | {:error, Ecto.Changeset.t()}
  def update_cycle(%Cycle{} = cycle, attrs) when is_map(attrs) do
    cycle |> Cycle.changeset(normalize_keys(attrs)) |> Repo.update()
  end

  @doc "Lists cycles ordered newest first, optionally filtered by `project_id`."
  @spec list_cycles(keyword()) :: [Cycle.t()]
  def list_cycles(opts \\ []) do
    project_id = Keyword.get(opts, :project_id)
    limit = Keyword.get(opts, :limit, 20)

    base = from(c in Cycle, order_by: [desc: c.cycle_number, desc: c.inserted_at], limit: ^limit, preload: [:report_card])
    query = if is_binary(project_id), do: from(c in base, where: c.project_id == ^project_id), else: base
    Repo.all(query)
  end

  @doc "Persists a Report Card linked to a cycle."
  @spec record_report_card(map()) :: {:ok, ReportCard.t()} | {:error, Ecto.Changeset.t()}
  def record_report_card(attrs) when is_map(attrs) do
    %ReportCard{} |> ReportCard.changeset(normalize_keys(attrs)) |> Repo.insert()
  end

  @doc "Returns the most recent Report Card for `project_id`, if any."
  @spec latest_report_card(String.t()) :: ReportCard.t() | nil
  def latest_report_card(project_id) when is_binary(project_id) do
    from(rc in ReportCard,
      where: rc.project_id == ^project_id,
      order_by: [desc: rc.inserted_at],
      limit: 1,
      preload: [:cycle]
    )
    |> Repo.one()
  end

  @doc "Lists all work items belonging to a specific cycle."
  @spec list_cycle_work_items(integer()) :: [WorkItem.t()]
  def list_cycle_work_items(cycle_id) when is_integer(cycle_id) do
    from(w in WorkItem, where: w.cycle_id == ^cycle_id, order_by: [asc: w.id])
    |> Repo.all()
  end

  @doc "Returns retired work items from the most recent `cooldown_cycles` closed cycles for cooldown enforcement."
  @spec recent_retired_cycle_items(String.t(), non_neg_integer()) :: [WorkItem.t()]
  def recent_retired_cycle_items(_project_id, 0), do: []

  def recent_retired_cycle_items(project_id, cooldown_cycles) when is_binary(project_id) and cooldown_cycles > 0 do
    recent_cycle_ids =
      from(c in Cycle,
        where: c.project_id == ^project_id and c.state in ["completed", "timed_out"],
        order_by: [desc: c.cycle_number],
        limit: ^cooldown_cycles,
        select: c.id
      )
      |> Repo.all()

    if recent_cycle_ids == [] do
      []
    else
      from(w in WorkItem,
        where: w.project_id == ^project_id and w.cycle_id in ^recent_cycle_ids and w.state == "retired",
        order_by: [desc: w.updated_at]
      )
      |> Repo.all()
    end
  end

  @doc "Computes total estimated spend (micro-USD) across all runs belonging to work items in `cycle_id`."
  @spec cycle_spend_micro(integer()) :: non_neg_integer()
  def cycle_spend_micro(cycle_id) when is_integer(cycle_id) do
    from(r in Run,
      join: w in WorkItem,
      on: w.id == r.work_item_id,
      where: w.cycle_id == ^cycle_id,
      select: coalesce(sum(r.estimated_cost_usd_micro), 0)
    )
    |> Repo.one() || 0
  end

  # --- Artifacts (48h TTL) ---

  @doc "Records a captured image artifact, deduplicating identical `{lease_id, sha256}` uploads."
  @spec record_artifact(map()) :: {:ok, Artifact.t()} | {:error, Ecto.Changeset.t()}
  def record_artifact(attrs) when is_map(attrs) do
    now = DateTime.utc_now()

    params =
      attrs
      |> normalize_keys()
      |> Map.put_new("uid", "art_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower))
      |> Map.put_new("captured_at", now)
      |> Map.put_new("expires_at", DateTime.add(now, 48 * 3600, :second))

    case existing_lease_artifact(params["lease_id"], params["sha256"]) do
      %Artifact{} = existing -> {:ok, existing}
      nil -> %Artifact{} |> Artifact.changeset(params) |> Repo.insert()
    end
  end

  @doc "Fetches a single artifact by `uid` with its project, work item, and cycle preloaded."
  @spec get_artifact_by_uid(String.t()) :: Artifact.t() | nil
  def get_artifact_by_uid(uid) when is_binary(uid) do
    from(a in Artifact, where: a.uid == ^uid, preload: [:project, :work_item, :cycle, :run])
    |> Repo.one()
  end

  @doc "Lists non-expired image artifacts ordered newest first, respecting redaction and a max 48h window."
  @spec list_artifacts(keyword()) :: [Artifact.t()]
  def list_artifacts(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    hours = opts |> Keyword.get(:hours, 48) |> clamp_range(1, 48)
    limit = opts |> Keyword.get(:limit, 48) |> clamp_range(1, 100)
    since = DateTime.add(now, -hours * 3600, :second)
    exclude_redacted? = Keyword.get(opts, :exclude_redacted, true)

    base =
      from(a in Artifact,
        left_join: p in Project,
        on: p.id == a.project_id,
        left_join: w in WorkItem,
        on: w.id == a.work_item_id,
        where: a.expires_at > ^now and a.captured_at >= ^since,
        order_by: [desc: a.captured_at, desc: a.id],
        limit: ^limit,
        preload: [:project, :work_item, :cycle, :run]
      )

    base
    |> maybe_exclude_redacted(exclude_redacted?)
    |> filter_artifact_opt(:project_id, Keyword.get(opts, :project_id))
    |> filter_artifact_opt(:work_item_id, Keyword.get(opts, :work_item_id))
    |> filter_artifact_opt(:work_item_key, Keyword.get(opts, :work_item_key))
    |> filter_artifact_opt(:cycle_id, Keyword.get(opts, :cycle_id))
    |> filter_artifact_opt(:node_id, Keyword.get(opts, :node_id))
    |> filter_artifact_opt(:lease_id, Keyword.get(opts, :lease_id))
    |> Repo.all()
  end

  @doc "Returns a map of `work_item_id => non_expired_artifact_count` for the given work item ids."
  @spec artifact_counts_by_work_item_ids([integer()]) :: %{optional(integer()) => non_neg_integer()}
  def artifact_counts_by_work_item_ids([]), do: %{}

  def artifact_counts_by_work_item_ids(ids) when is_list(ids) do
    now = DateTime.utc_now()

    from(a in Artifact,
      where: a.work_item_id in ^ids and a.expires_at > ^now,
      group_by: a.work_item_id,
      select: {a.work_item_id, count(a.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "Deletes all expired artifact rows (`expires_at <= cutoff`) and returns their `storage_path`s."
  @spec delete_expired_artifacts(DateTime.t()) :: [String.t()]
  def delete_expired_artifacts(cutoff \\ DateTime.utc_now()) do
    expired =
      from(a in Artifact, where: a.expires_at <= ^cutoff, select: {a.id, a.storage_path})
      |> Repo.all()

    ids = Enum.map(expired, &elem(&1, 0))
    if ids != [], do: Repo.delete_all(from(a in Artifact, where: a.id in ^ids))
    Enum.map(expired, &elem(&1, 1))
  end

  @doc "Evicts oldest artifact rows until total `byte_size <= max_bytes`, returning evicted `storage_path`s."
  @spec evict_artifacts_over_bytes(non_neg_integer()) :: [String.t()]
  def evict_artifacts_over_bytes(max_bytes) when is_integer(max_bytes) and max_bytes >= 0 do
    rows =
      from(a in Artifact, order_by: [desc: a.captured_at, desc: a.id], select: {a.id, a.byte_size, a.storage_path})
      |> Repo.all()

    {to_evict_ids, to_evict_paths, _kept_bytes} =
      Enum.reduce(rows, {[], [], 0}, fn {id, size, path}, {ids, paths, total} ->
        if total + size <= max_bytes do
          {ids, paths, total + size}
        else
          {[id | ids], [path | paths], total}
        end
      end)

    if to_evict_ids != [], do: Repo.delete_all(from(a in Artifact, where: a.id in ^to_evict_ids))
    to_evict_paths
  end

  # --- Progress Samples & 48h Time-Series Analytics ---

  @doc "Persists a periodic progress & resource sample."
  @spec record_progress_sample(map()) :: {:ok, ProgressSample.t()} | {:error, Ecto.Changeset.t()}
  def record_progress_sample(attrs) when is_map(attrs) do
    params =
      attrs
      |> normalize_keys()
      |> Map.put_new("observed_at", DateTime.utc_now())

    %ProgressSample{} |> ProgressSample.changeset(params) |> Repo.insert()
  end

  @doc "Lists progress samples within the last `hours` (clamped 1..48), ordered chronologically."
  @spec list_progress_samples(keyword()) :: [ProgressSample.t()]
  def list_progress_samples(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    hours = opts |> Keyword.get(:hours, 48) |> clamp_range(1, 48)
    since = DateTime.add(now, -hours * 3600, :second)

    from(s in ProgressSample, where: s.observed_at >= ^since, order_by: [asc: s.observed_at])
    |> Repo.all()
  end

  @doc "Deletes progress samples older than `cutoff`."
  @spec prune_progress_samples(DateTime.t()) :: non_neg_integer()
  def prune_progress_samples(cutoff) do
    {count, _} = Repo.delete_all(from(s in ProgressSample, where: s.observed_at < ^cutoff))
    count
  end

  @doc "Deletes quota snapshots older than `cutoff`."
  @spec prune_quota_snapshots(DateTime.t()) :: non_neg_integer()
  def prune_quota_snapshots(cutoff) do
    {count, _} = Repo.delete_all(from(q in QuotaSnapshot, where: q.observed_at < ^cutoff))
    count
  end

  @doc "Lists terminal (`done`/`retired`) work items for disk hygiene orphan reclamation."
  @spec list_terminal_work_item_keys() :: [%{key: String.t(), project_id: String.t(), updated_at: DateTime.t()}]
  def list_terminal_work_item_keys do
    from(w in WorkItem,
      where: w.state in ["done", "retired"],
      select: %{key: w.key, project_id: w.project_id, updated_at: w.updated_at}
    )
    |> Repo.all()
  end

  @doc "Computes progress-over-time analytics for the last `6h`, `24h`, or `48h` window."
  @spec progress_series(keyword()) :: map()
  def progress_series(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    hours = opts |> Keyword.get(:hours, 24) |> clamp_range(1, 48)
    project_id = Keyword.get(opts, :project_id)
    since = DateTime.add(now, -hours * 3600, :second)

    terminal_items = query_terminal_items_since(since, project_id)
    runs = query_runs_since(since, project_id)
    buckets = build_hourly_buckets(now, hours, terminal_items, runs)
    samples = list_progress_samples(hours: hours, now: now)
    active_cycles = active_cycles_progress(project_id, now)
    recent_cycles = list_cycles(project_id: project_id, limit: 8)

    %{
      window_hours: hours,
      observed_at: DateTime.to_iso8601(now),
      hourly: buckets,
      totals: %{
        done: Enum.sum(Enum.map(buckets, & &1.done)),
        retired: Enum.sum(Enum.map(buckets, & &1.retired)),
        runs: Enum.sum(Enum.map(buckets, & &1.runs)),
        ok_runs: Enum.sum(Enum.map(buckets, & &1.ok_runs)),
        cost_usd: Float.round(Enum.sum(Enum.map(buckets, & &1.cost_usd)), 4)
      },
      samples: samples,
      active_cycles: active_cycles,
      recent_cycles: recent_cycles
    }
  end

  defp existing_lease_artifact(lease_id, sha256) when is_binary(lease_id) and is_binary(sha256) do
    from(a in Artifact, where: a.lease_id == ^lease_id and a.sha256 == ^sha256, limit: 1)
    |> Repo.one()
  end

  defp existing_lease_artifact(_, _), do: nil

  defp maybe_exclude_redacted(query, true) do
    from([a, p, _w] in query, where: is_nil(p.id) or p.redact == false)
  end

  defp maybe_exclude_redacted(query, _), do: query

  defp filter_artifact_opt(query, _field, nil), do: query
  defp filter_artifact_opt(query, _field, ""), do: query
  defp filter_artifact_opt(query, :project_id, val), do: from([a, _p, _w] in query, where: a.project_id == ^val)
  defp filter_artifact_opt(query, :work_item_id, val), do: from([a, _p, _w] in query, where: a.work_item_id == ^val)
  defp filter_artifact_opt(query, :cycle_id, val), do: from([a, _p, _w] in query, where: a.cycle_id == ^val)
  defp filter_artifact_opt(query, :node_id, val), do: from([a, _p, _w] in query, where: a.node_id == ^val)
  defp filter_artifact_opt(query, :lease_id, val), do: from([a, _p, _w] in query, where: a.lease_id == ^val)

  defp filter_artifact_opt(query, :work_item_key, val) do
    upper = String.upcase(String.trim(to_string(val)))
    from([_a, _p, w] in query, where: w.key == ^upper)
  end

  defp query_terminal_items_since(since, project_id) do
    base =
      from(w in WorkItem,
        where: w.state in ["done", "retired"] and w.updated_at >= ^since,
        select: %{state: w.state, updated_at: w.updated_at}
      )

    query = if is_binary(project_id) and project_id != "", do: from(w in base, where: w.project_id == ^project_id), else: base
    Repo.all(query)
  end

  defp query_runs_since(since, project_id) do
    base =
      from(r in Run,
        where: r.started_at >= ^since,
        select: %{status: r.status, started_at: r.started_at, cost_micro: r.estimated_cost_usd_micro}
      )

    query = if is_binary(project_id) and project_id != "", do: from(r in base, where: r.project_id == ^project_id), else: base
    Repo.all(query)
  end

  defp build_hourly_buckets(now, hours, terminal_items, runs) do
    end_hour_unix = div(DateTime.to_unix(now, :second), 3600) * 3600
    start_hour_unix = end_hour_unix - (hours - 1) * 3600

    done_by_hr = count_by_hour(Enum.filter(terminal_items, &(&1.state == "done")), & &1.updated_at)
    retired_by_hr = count_by_hour(Enum.filter(terminal_items, &(&1.state == "retired")), & &1.updated_at)
    runs_by_hr = Enum.group_by(runs, &hour_floor(&1.started_at))

    0..(hours - 1)
    |> Enum.map_reduce(0, fn offset, cum_done ->
      hr = start_hour_unix + offset * 3600
      done = Map.get(done_by_hr, hr, 0)
      retired = Map.get(retired_by_hr, hr, 0)
      hr_runs = Map.get(runs_by_hr, hr, [])
      ok_runs = Enum.count(hr_runs, &(&1.status == "ok"))
      cost_usd = Float.round(Enum.sum(Enum.map(hr_runs, & &1.cost_micro)) / 1_000_000, 4)
      next_cum = cum_done + done
      dt = DateTime.from_unix!(hr, :second)

      bucket = %{
        hour: DateTime.to_iso8601(dt),
        label: Calendar.strftime(dt, "%H:00"),
        done: done,
        retired: retired,
        runs: length(hr_runs),
        ok_runs: ok_runs,
        cost_usd: cost_usd,
        cumulative_done: next_cum
      }

      {bucket, next_cum}
    end)
    |> elem(0)
  end

  defp count_by_hour(rows, dt_fun) do
    Enum.frequencies_by(rows, fn row -> hour_floor(dt_fun.(row)) end)
  end

  defp hour_floor(%DateTime{} = dt), do: div(DateTime.to_unix(dt, :second), 3600) * 3600
  defp hour_floor(_), do: 0

  defp active_cycles_progress(project_id, now) do
    base =
      from(c in Cycle,
        where: c.state in ["report_card", "executing"],
        order_by: [desc: c.cycle_number],
        preload: [:report_card]
      )

    query = if is_binary(project_id) and project_id != "", do: from(c in base, where: c.project_id == ^project_id), else: base

    query
    |> Repo.all()
    |> Enum.map(fn cycle ->
      items = list_cycle_work_items(cycle.id)
      counts = Enum.frequencies_by(items, & &1.state)
      total = max(length(items), cycle.target_batch_size || 0)
      done = Map.get(counts, "done", 0)
      retired = Map.get(counts, "retired", 0)
      terminal = done + retired
      pct = if total > 0, do: Float.round(terminal * 100.0 / total, 1), else: 0.0
      remaining_sec = if cycle.deadline_at, do: max(DateTime.diff(cycle.deadline_at, now, :second), 0), else: nil

      %{
        id: cycle.id,
        project_id: cycle.project_id,
        cycle_number: cycle.cycle_number,
        state: cycle.state,
        total: total,
        done: done,
        verifying: Map.get(counts, "verifying", 0),
        in_progress: Map.get(counts, "in_progress", 0),
        ready: Map.get(counts, "ready", 0),
        retired: retired,
        progress_pct: pct,
        deadline_remaining_sec: remaining_sec
      }
    end)
  end

  defp clamp_range(val, min_v, max_v) when is_integer(val), do: val |> max(min_v) |> min(max_v)
  defp clamp_range(_, min_v, _max_v), do: min_v

  defp attach_initial_dependencies!(_item, []), do: :ok

  defp attach_initial_dependencies!(item, deps) when is_list(deps) do
    Enum.each(deps, fn dep_ref ->
      case get_work_item(dep_ref) do
        %WorkItem{} = target ->
          case add_dependency(item, target) do
            {:ok, _} -> :ok
            {:error, reason} -> Repo.rollback(reason)
          end

        nil ->
          Repo.rollback({:dependency_not_found, dep_ref})
      end
    end)
  end

  defp reaches?(current_id, target_id, visited) do
    cond do
      current_id == target_id ->
        true

      Map.has_key?(visited, current_id) ->
        false

      true ->
        next_ids =
          from(d in WorkItemDependency, where: d.work_item_id == ^current_id, select: d.depends_on_id)
          |> Repo.all()

        next_visited = Map.put(visited, current_id, true)
        Enum.any?(next_ids, &reaches?(&1, target_id, next_visited))
    end
  end

  defp maybe_preload(nil, _opts), do: nil

  defp maybe_preload(item, opts) do
    if Keyword.get(opts, :preload, false) do
      Repo.preload(item, [
        :project,
        :scorecards,
        :runs,
        :reviews,
        council_sessions: :ballots,
        verification_matrices: :results
      ])
    else
      item
    end
  end

  defp filter_opt(query, _field, nil), do: query
  defp filter_opt(query, _field, ""), do: query
  defp filter_opt(query, :project_id, val), do: from(w in query, where: w.project_id == ^val)
  defp filter_opt(query, :state, val), do: from(w in query, where: w.state == ^val)
  defp filter_opt(query, :platform, val), do: from(w in query, where: w.platform == ^val)

  defp filter_search(query, nil), do: query
  defp filter_search(query, ""), do: query

  defp filter_search(query, term) when is_binary(term) do
    pattern = "%" <> String.trim(term) <> "%"
    from(w in query, where: like(w.key, ^pattern) or like(w.title, ^pattern) or like(w.description, ^pattern))
  end

  defp normalize_keys(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end
end
