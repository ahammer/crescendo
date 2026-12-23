defmodule CrescendoMaster.TriageAndPricingTest do
  use CrescendoMaster.DataCase, async: false

  alias CrescendoCore.Pricing
  alias CrescendoMaster.{AutopilotRunner, Board, Triage}

  test "Pricing estimates API-equivalent micro-USD across Gemini, Claude, and Codex" do
    usage = %{input_tokens: 100_000, cache_read_tokens: 50_000, output_tokens: 10_000}
    cost_h = Pricing.estimate_micro_usd("gemini-4-hydrogen-medium", usage)
    cost_he = Pricing.estimate_micro_usd("gemini-helium-medium", usage)
    cost_orch_c = Pricing.estimate_micro_usd("gemini-pro-orchestrator", usage)
    cost_orch_n = Pricing.estimate_micro_usd("gemini-pro-orchestrator-neon", usage)
    cost_n = Pricing.estimate_micro_usd("gemini-4-neon-high", %{input_tokens: 100_000, cache_read_tokens: 0, output_tokens: 10_000})
    cost_opus56 = Pricing.estimate_micro_usd("claude-opus-5-6", usage)
    cost_opus55 = Pricing.estimate_micro_usd("claude-opus-5-5", usage)

    assert cost_h > 0
    assert cost_he > cost_h
    assert cost_orch_c > cost_he
    assert cost_orch_n > cost_orch_c
    assert cost_n > cost_orch_n
    assert cost_opus56 == 410_000
    assert cost_opus55 > cost_opus56
  end

  test "Triage classifies routine item with single AGY call and escalates complex item to 3-model Council" do
    {:ok, project} = Board.upsert_project(%{id: "demo", name: "Demo", repo_slug: "o/r", auto_promote_min_score: 4.0})
    {:ok, routine_item} = Board.create_work_item(%{project_id: project.id, source: "research", title: "Fix typo in docs"})

    routine_runner = fn _prompt, _opts ->
      {:ok,
       %{
         "complexity" => "routine",
         "risk" => "low",
         "platform" => "any",
         "required_capabilities" => [],
         "impact" => 5,
         "confidence" => 5,
         "effort" => 1,
         "alignment" => 5,
         "ambiguous" => false,
         "rationale" => "clear doc typo fix"
       }}
    end

    assert {:ok, %{promoted: true, council: nil, work_item: updated}} =
             Triage.triage_item(routine_item, triage_runner: routine_runner)

    assert updated.state == "ready"
    assert updated.complexity == "routine"
    assert updated.risk == "low"

    {:ok, complex_item} = Board.create_work_item(%{project_id: project.id, title: "Redesign consensus lease protocol"})

    complex_runner = fn _prompt, _opts ->
      {:ok,
       %{
         "complexity" => "complex",
         "risk" => "high",
         "platform" => "linux",
         "required_capabilities" => ["gpu"],
         "impact" => 5,
         "confidence" => 4,
         "effort" => 4,
         "alignment" => 5,
         "ambiguous" => false,
         "rationale" => "concurrency protocol change"
       }}
    end

    council_runner = fn _panelist, _prompt, _opts ->
      {:ok,
       %{
         status: :ok,
         structured_output: %{
           "complexity" => "complex",
           "risk" => "high",
           "platform" => "linux",
           "required_capabilities" => ["gpu"],
           "impact" => 5,
           "confidence" => 4,
           "effort" => 4,
           "alignment" => 5,
           "ambiguous" => false,
           "rationale" => "council confirmed complex/high",
           "disagreement_summary" => "unanimous"
         }
       }}
    end

    assert {:ok, %{council: %{quorum_status: "full"}, work_item: c_updated}} =
             Triage.triage_item(complex_item, triage_runner: complex_runner, council_runner: council_runner)

    assert c_updated.complexity == "complex"
    assert c_updated.risk == "high"
    assert "gpu" in c_updated.required_capabilities
  end

  test "AutopilotRunner enforces interval/cap, deduplicates titles, sanitizes capabilities, and auto-promotes high scores" do
    tmp = Path.join(System.tmp_dir!(), "crescendo_ap_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)

    {:ok, project} =
      Board.upsert_project(%{
        id: "metalrain",
        name: "MetalRain",
        repo_slug: "ahammer/metalrain",
        auto_promote_min_score: 4.0,
        config_json: %{
          "delivery_mode" => "github_pr",
          "autopilot" => %{
            "enabled" => true,
            "every" => "30m",
            "when" => "idle",
            "max_active_items" => 2,
            "max_proposals_per_run" => 3
          }
        }
      })

    assert AutopilotRunner.due?(project, tmp, project_active_leases: 0)
    refute AutopilotRunner.due?(project, tmp, project_active_leases: 1)

    runner = fn _proj, _ws, _prompt ->
      {:ok,
       %{
         "summary" => "Found 2 concrete MetalRain improvements.",
         "proposals" => [
           %{
             "title" => "Fix shader compile warning in worldgen",
             "description" => "Clean up unused WGSL binding warning.",
             "acceptance_criteria" => "cargo xtask ci worker passes cleanly",
             "complexity" => "routine",
             "risk" => "low",
             "platform" => "linux",
             "required_capabilities" => ["rust", "wgsl", "gpu"],
             "composite_score" => 4.4,
             "rationale" => "High value low risk cleanup"
           },
           %{
             "title" => "Fix shader compile warning in worldgen",
             "description" => "Duplicate title should be skipped",
             "acceptance_criteria" => "N/A",
             "complexity" => "routine",
             "risk" => "low",
             "platform" => "linux",
             "required_capabilities" => [],
             "composite_score" => 4.2,
             "rationale" => "duplicate"
           },
           %{
             "title" => "Optional docs rewording",
             "description" => "Minor phrasing tweak",
             "acceptance_criteria" => "Docs updated",
             "complexity" => "routine",
             "risk" => "low",
             "platform" => "any",
             "required_capabilities" => [],
             "composite_score" => 3.2,
             "rationale" => "Below auto-promote threshold"
           }
         ]
       }}
    end

    assert {:ok, res} =
             AutopilotRunner.run_for_project(project, state_root: tmp, workspace: tmp, open_prs: [], runner: runner)

    assert res.proposed == 3
    assert res.promoted == 1
    assert res.skipped_duplicates == 1
    assert length(res.created) == 2

    [high_item, low_item] = res.created
    assert high_item.state == "ready"
    assert low_item.state == "inbox"

    stored_high = Board.get_work_item(high_item.key)
    assert stored_high.required_capabilities == ["gpu"]

    # Interval gate prevents immediate re-run
    refute AutopilotRunner.due?(project, tmp, project_active_leases: 0)
  end
end
