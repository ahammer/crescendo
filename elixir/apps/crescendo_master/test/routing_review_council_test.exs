defmodule CrescendoMaster.RoutingReviewCouncilTest do
  use CrescendoMaster.DataCase, async: false

  alias CrescendoMaster.{Board, Council, ReviewPolicy, Throttle}
  alias CrescendoMaster.Routing.{Catalog, PolicyState, Resolver}
  alias CrescendoMaster.Schema.{Project, Review, VerificationMatrix, VerificationResult, WorkItem}

  test "Resolver enables Claude Opus 5.6 primary pool alongside Codex and AGY Gemini with 3-way weighted delivery" do
    assert Catalog.role_allowed?("claude", :delivery)
    assert Catalog.role_allowed?("claude", :delivery_spillover)
    assert Catalog.role_allowed?("claude", :research)
    assert Catalog.role_allowed?("codex", :delivery)
    assert Catalog.role_allowed?("codex", :delivery_spillover)
    assert Catalog.role_allowed?("agy:3p", :delivery_spillover)

    # Frontier research (Report Card) routes to Claude Opus 5.6 xhigh when healthy, falling back to Codex
    assert {:ok, rc_route} =
             Resolver.resolve(%{"complexity" => "exceptional", "risk" => "normal"}, :research, {"metalrain", :report_card},
               frontier_enabled: true
             )

    assert rc_route.pool_id == "claude"
    assert rc_route.model == "claude-opus-5-6"
    assert rc_route.effort == "xhigh"

    assert {:ok, rc_fallback} =
             Resolver.resolve(%{"complexity" => "exceptional", "risk" => "normal"}, :research, {"metalrain", :report_card},
               frontier_enabled: true,
               pool_states: %{"claude" => :paused, "codex" => :ok, "agy:gemini" => :ok}
             )

    assert rc_fallback.pool_id == "codex"
    assert rc_fallback.model == "gpt-6.3-astra"
    assert rc_fallback.effort == "xhigh"

    # Weighted delivery splits deterministically 3-way across Claude (Opus 5.6), Codex (Astra 6.3), and AGY Gemini
    picks =
      for i <- 1..150 do
        {:ok, r} = Resolver.resolve(%{"complexity" => "standard", "risk" => "normal"}, :delivery, "CR-#{i}", frontier_enabled: false)
        {r.pool_id, r.model}
      end

    claude_count = Enum.count(picks, fn {p, m} -> p == "claude" and m == "claude-opus-5-6" end)
    codex_count = Enum.count(picks, fn {p, m} -> p == "codex" and m == "gpt-6.3-astra" end)
    gemini_count = Enum.count(picks, fn {p, m} -> p == "agy:gemini" and m == "gemini-pro-orchestrator-neon" end)
    assert claude_count + codex_count + gemini_count == 150
    assert claude_count > 25
    assert codex_count > 25
    assert gemini_count > 25

    # When all three primary delivery pools hit soft_limit, delivery spills to agy:3p
    assert {:ok, spilled} =
             Resolver.resolve(%{"complexity" => "standard", "risk" => "normal"}, :delivery, "CR-1",
               pool_states: %{"claude" => :soft_limit, "codex" => :soft_limit, "agy:gemini" => :soft_limit, "agy:3p" => :ok}
             )

    assert spilled.pool_id == "agy:3p"
    assert spilled.spillover_reason != nil

    # When all four pools are paused, delivery waits cleanly
    assert {:wait, _} =
             Resolver.resolve(%{"complexity" => "standard", "risk" => "normal"}, :delivery, "CR-1",
               pool_states: %{"claude" => :paused, "codex" => :paused, "agy:gemini" => :paused, "agy:3p" => :paused}
             )
  end

  test "Resolver enables Frontier tiers on Opus 5.6 / Astra 6.3 / Neon, caps when FrontierMode is off, and escalates cross-provider on retry >= 2" do
    # Routine non-Frontier stays on standalone Gemini Helium Medium / Claude Sonnet 5.5
    assert {:ok, routine_gemini_delivery} =
             Resolver.resolve(%{"complexity" => "routine", "risk" => "low"}, :delivery, "CR-7",
               frontier_enabled: false,
               pinned_pool: "agy:gemini"
             )

    assert routine_gemini_delivery.tier == 0
    assert routine_gemini_delivery.model == "gemini-helium-medium"
    assert routine_gemini_delivery.settings_json == nil

    assert {:ok, routine_claude_delivery} =
             Resolver.resolve(%{"complexity" => "routine", "risk" => "low"}, :delivery, "CR-7",
               frontier_enabled: false,
               pinned_pool: "claude"
             )

    assert routine_claude_delivery.tier == 0
    assert routine_claude_delivery.model == "claude-sonnet-5-5"
    assert routine_claude_delivery.effort == "low"

    # Standard work defaults to tier_2 when Frontier is enabled (pinned pools check exact tier_2 models)
    assert {:ok, std_gemini_delivery} =
             Resolver.resolve(%{"complexity" => "standard", "risk" => "normal"}, :delivery, "CR-8", pinned_pool: "agy:gemini")

    assert std_gemini_delivery.tier == 2
    assert std_gemini_delivery.model == "gemini-pro-orchestrator-neon"

    assert std_gemini_delivery.settings_json == %{
             "orchestrator" => %{"planner" => "gemini-4-neon-xhigh", "executor" => "gemini-helium-high"}
           }

    assert Catalog.family_of(std_gemini_delivery.model, :agy) == :gemini
    assert Catalog.family_of(routine_gemini_delivery.model, :agy) == :gemini

    assert {:ok, std_claude_delivery} =
             Resolver.resolve(%{"complexity" => "standard", "risk" => "normal"}, :delivery, "CR-8", pinned_pool: "claude")

    assert std_claude_delivery.tier == 2
    assert std_claude_delivery.model == "claude-opus-5-6"
    assert std_claude_delivery.effort == "high"

    assert {:ok, std_codex_delivery} =
             Resolver.resolve(%{"complexity" => "standard", "risk" => "normal"}, :delivery, "CR-8", pinned_pool: "codex")

    assert std_codex_delivery.tier == 2
    assert std_codex_delivery.model == "gpt-6.3-astra"
    assert std_codex_delivery.effort == "high"

    # Cross-family code review for Gemini PR prefers direct Claude Opus 5.6 (high)
    assert {:ok, std_opus_review} =
             Resolver.resolve(%{"complexity" => "standard", "risk" => "normal"}, :reviewer, "CR-8",
               previous_family: :gemini,
               exclude_families: [:gemini]
             )

    assert std_opus_review.tier == 2
    assert std_opus_review.pool_id == "claude"
    assert std_opus_review.model == "claude-opus-5-6"
    assert std_opus_review.effort == "high"

    # When Claude is excluded, review falls to Codex gpt-6.3-astra
    assert {:ok, std_astra_review} =
             Resolver.resolve(%{"complexity" => "standard", "risk" => "normal"}, :reviewer, "CR-8",
               previous_family: :claude,
               exclude_families: [:gemini, :claude]
             )

    assert std_astra_review.tier == 2
    assert std_astra_review.model == "gpt-6.3-astra"

    # When direct Claude is paused, Claude-family review falls back to agy:3p Opus 5.5
    assert {:ok, agy_3p_opus_review} =
             Resolver.resolve(%{"complexity" => "standard", "risk" => "normal"}, :reviewer, "CR-8",
               previous_family: :openai,
               exclude_families: [:gemini, :openai],
               pool_states: %{"claude" => :paused, "agy:3p" => :ok}
             )

    assert agy_3p_opus_review.tier == 2
    assert agy_3p_opus_review.pool_id == "agy:3p"
    assert agy_3p_opus_review.model == "claude-opus-5-5-medium"

    assert {:ok, default_uncapped} =
             Resolver.resolve(%{"complexity" => "exceptional", "risk" => "high"}, :delivery, "CR-9")

    assert default_uncapped.tier == 3
    assert default_uncapped.cap_reason == nil

    assert {:ok, capped} =
             Resolver.resolve(%{"complexity" => "exceptional", "risk" => "high"}, :delivery, "CR-9", frontier_enabled: false)

    assert capped.tier == 2
    assert capped.cap_reason == "frontier_mode_off"

    assert {:ok, std_non_frontier_gemini} =
             Resolver.resolve(%{"complexity" => "standard", "risk" => "normal"}, :delivery, "CR-9",
               frontier_enabled: false,
               pinned_pool: "agy:gemini"
             )

    assert std_non_frontier_gemini.tier == 1
    assert std_non_frontier_gemini.model == "gemini-pro-orchestrator-neon"

    assert std_non_frontier_gemini.settings_json == %{
             "orchestrator" => %{"planner" => "gemini-4-neon-xhigh", "executor" => "gemini-helium-medium"}
           }

    assert {:ok, max_frontier_gemini} =
             Resolver.resolve(%{"complexity" => "exceptional", "risk" => "high"}, :delivery, "CR-9",
               frontier_enabled: true,
               pinned_pool: "agy:gemini"
             )

    assert max_frontier_gemini.tier == 3
    assert max_frontier_gemini.model == "gemini-pro-orchestrator-neon"

    assert max_frontier_gemini.settings_json == %{
             "orchestrator" => %{"planner" => "gemini-4-neon-xhigh", "executor" => "gemini-helium-xhigh"}
           }

    assert {:ok, std_non_frontier_claude} =
             Resolver.resolve(%{"complexity" => "standard", "risk" => "normal"}, :delivery, "CR-9",
               frontier_enabled: false,
               pinned_pool: "claude"
             )

    assert std_non_frontier_claude.tier == 1
    assert std_non_frontier_claude.model == "claude-opus-5-6"
    assert std_non_frontier_claude.effort == "medium"

    assert {:ok, max_frontier_claude} =
             Resolver.resolve(%{"complexity" => "exceptional", "risk" => "high"}, :delivery, "CR-9",
               frontier_enabled: true,
               pinned_pool: "claude"
             )

    assert max_frontier_claude.tier == 3
    assert max_frontier_claude.model == "claude-opus-5-6"
    assert max_frontier_claude.effort == "xhigh"

    assert {:ok, std_non_frontier_codex} =
             Resolver.resolve(%{"complexity" => "standard", "risk" => "normal"}, :delivery, "CR-9",
               frontier_enabled: false,
               pinned_pool: "codex"
             )

    assert std_non_frontier_codex.tier == 1
    assert std_non_frontier_codex.model == "gpt-6.3-astra"
    assert std_non_frontier_codex.effort == "medium"

    assert {:ok, uncapped} =
             Resolver.resolve(%{"complexity" => "exceptional", "risk" => "high"}, :delivery, "CR-9", frontier_enabled: true)

    assert uncapped.tier == 3
    assert uncapped.cap_reason == nil

    # Stuck retry (attempt 2) switches away from previous :gemini family
    assert {:ok, retry} =
             Resolver.resolve(%{"complexity" => "standard", "risk" => "normal"}, :delivery, "CR-9",
               attempt: 2,
               previous_family: :gemini
             )

    assert retry.family != :gemini
    assert retry.role == :escalation
  end

  test "PolicyState disables work FrontierMode by default and persists gain and FrontierMode atomically" do
    tmp = Path.join(System.tmp_dir!(), "crescendo_pol_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(tmp) end)

    assert %{enabled: false, expires_at: nil, error: nil} = PolicyState.frontier_status(tmp)

    assert {:ok, %{gain: 1.5}} = PolicyState.set_gain(tmp, 1.5)
    assert PolicyState.gain_status(tmp).gain == 1.5

    assert {:ok, %{enabled: false, expires_at: nil}} = PolicyState.set_frontier(tmp, false)
    assert PolicyState.frontier_status(tmp).enabled == false

    assert {:ok, %{enabled: true, expires_at: nil}} = PolicyState.set_frontier(tmp, true)
    assert PolicyState.frontier_status(tmp).enabled == true

    future = DateTime.add(DateTime.utc_now(), 3600, :second)
    assert {:ok, %{enabled: true, expires_at: exp}} = PolicyState.set_frontier(tmp, true, future)
    assert is_binary(exp)
    assert PolicyState.frontier_status(tmp, DateTime.add(future, 60, :second)).enabled == false
  end

  test "ReviewPolicy enforces tiered single vs dual reviews and best-effort OS matrix" do
    project = %Project{id: "demo", name: "Demo", repo_slug: "o/r", autopilot_merge: true}

    normal_item = %WorkItem{
      key: "CR-10",
      complexity: "standard",
      risk: "normal",
      pr_head_sha: "sha1",
      author_provider: "agy",
      author_model: "gemini-4-carbon-medium"
    }

    assert {:ok, [rev1]} = ReviewPolicy.plan_reviewers(normal_item)
    assert rev1.family != :gemini
    assert rev1.tier >= 2

    # Even routine items keep Frontier (tier >= 2) for code reviews
    routine_item = %{normal_item | complexity: "routine"}
    assert {:ok, [routine_rev]} = ReviewPolicy.plan_reviewers(routine_item)
    assert routine_rev.tier >= 2

    matrix_with_offline = %VerificationMatrix{
      pr_head_sha: "sha1",
      status: "passed",
      results: [
        %VerificationResult{platform: "linux", status: "passed"},
        %VerificationResult{platform: "macos", status: "skipped_offline"},
        %VerificationResult{platform: "windows", status: "passed"}
      ]
    }

    claude_approve = %Review{pr_head_sha: "sha1", provider: "claude", model: "claude-sonnet-5-5", family: "claude", verdict: "approve"}

    assert {:allow_merge, %{skipped_platforms: ["macos"]}} =
             ReviewPolicy.evaluate_merge_gate(project, normal_item, [claude_approve], matrix_with_offline)

    # High risk requires 2 reviews
    high_item = %{normal_item | risk: "high"}
    assert {:hold, _} = ReviewPolicy.evaluate_merge_gate(project, high_item, [claude_approve], matrix_with_offline)

    codex_approve = %Review{pr_head_sha: "sha1", provider: "codex", model: "gpt-6.2-sol", family: "openai", verdict: "approve"}

    assert {:allow_merge, %{required_reviews: 2}} =
             ReviewPolicy.evaluate_merge_gate(project, high_item, [claude_approve, codex_approve], matrix_with_offline)

    # Failed OS blocks merge even when reviews approve
    failed_matrix = %{matrix_with_offline | results: [%VerificationResult{platform: "windows", status: "failed", summary: "MSVC error"}]}
    assert {:request_changes, [_]} = ReviewPolicy.evaluate_merge_gate(project, normal_item, [claude_approve], failed_matrix)

    # Newer approval from the same provider/family supersedes an older stale request_changes on the same SHA
    stale_req = %Review{pr_head_sha: "sha1", provider: "claude", model: "claude-sonnet-5-5", family: "claude", verdict: "request_changes"}

    assert {:allow_merge, %{approvals: 1}} =
             ReviewPolicy.evaluate_merge_gate(project, normal_item, [stale_req, claude_approve], matrix_with_offline)

    # When all distinct-family reviewer pools are paused, an independent same-family approval unblocks merge
    gemini_approve = %Review{pr_head_sha: "sha1", provider: "agy", model: "gemini-4-neon-high", family: "gemini", verdict: "approve"}
    all_others_paused = %{"agy:gemini" => :ok, "agy:3p" => :paused, "claude" => :paused, "codex" => :paused}

    assert {:hold, _} = ReviewPolicy.evaluate_merge_gate(project, normal_item, [gemini_approve], matrix_with_offline)

    assert {:allow_merge, %{approvals: 1, same_family_fallback: true}} =
             ReviewPolicy.evaluate_merge_gate(project, normal_item, [gemini_approve], matrix_with_offline, pool_states: all_others_paused)

    # Complex / high-risk items (normally 2 reviews) degrade quorum to 1 when only 1 family is available,
    # while still enforcing 2 reviews whenever 2+ families are healthy.
    complex_item = %{normal_item | complexity: "complex"}

    assert {:allow_merge, %{approvals: 1, required_reviews: 1, degraded_review_quorum: true, same_family_fallback: true}} =
             ReviewPolicy.evaluate_merge_gate(project, complex_item, [gemini_approve], matrix_with_offline, pool_states: all_others_paused)

    two_families_active = %{"agy:gemini" => :ok, "codex" => :ok, "agy:3p" => :paused, "claude" => :paused}

    assert {:hold, "awaiting 1 more review(s) on sha1"} =
             ReviewPolicy.evaluate_merge_gate(project, complex_item, [codex_approve], matrix_with_offline, pool_states: two_families_active)

    assert {:allow_merge, %{approvals: 2, required_reviews: 2, degraded_review_quorum: false}} =
             ReviewPolicy.evaluate_merge_gate(project, complex_item, [codex_approve, gemini_approve], matrix_with_offline,
               pool_states: two_families_active
             )

    # Escalation also allows agy:gemini fallback when other pools are paused
    assert Catalog.role_allowed?("agy:gemini", :escalation)
  end

  test "Council runs panelists in parallel, tolerates secondary provider outage, and synthesizes via Chair" do
    {:ok, project} = Board.upsert_project(%{id: "demo", name: "Demo", repo_slug: "o/r"})
    {:ok, item} = Board.create_work_item(%{project_id: project.id, title: "Refactor scheduler"})

    runner = fn panelist, prompt, _opts ->
      cond do
        String.contains?(prompt, "Chair of the Crescendo") ->
          {:ok,
           %{status: :ok, structured_output: %{"complexity" => "complex", "risk" => "normal", "disagreement_summary" => "codex offline"}}}

        panelist.provider == :codex ->
          {:ok, %{status: :rate_limited, error: "429"}}

        true ->
          {:ok, %{status: :ok, structured_output: %{"complexity" => "complex", "risk" => "normal", "summary" => "needs careful design"}}}
      end
    end

    assert {:ok, res} =
             Council.convene("Triage CR-1",
               runner: runner,
               work_item_id: item.id,
               project_id: project.id,
               topic: "triage"
             )

    assert res.quorum_status == "partial"
    assert res.decision["complexity"] == "complex"
    assert length(res.ballots) == 3
    assert String.contains?(Council.format_markdown_summary(res), "Crescendo Council Scorecard")
  end

  test "Throttle evaluates 4 pools independently and respects optional daily budget caps" do
    now = DateTime.utc_now()
    cooldowns = %{"claude" => DateTime.add(now, 120, :second)}
    eval = Throttle.evaluate(%{}, %{"claude" => 0}, cooldowns, now: now)
    assert eval.pool_states["claude"] == :paused
    assert eval.pool_states["agy:gemini"] == :ok

    # Unlimited by default for subscription plans unless daily_budget_usd is explicitly configured
    high_spend = Throttle.evaluate(%{}, %{"claude" => 50_000_000}, %{}, now: now)
    assert high_spend.pool_states["claude"] == :ok

    capped = Throttle.evaluate(%{}, %{"claude" => 20_000_000}, %{}, now: now, pool_rules: %{"claude" => %{daily_budget_usd: 15.0}})
    assert capped.pool_states["claude"] == :paused
  end
end
