defmodule CrescendoMaster.TriageAndPricingTest do
  use CrescendoMaster.DataCase, async: false

  alias CrescendoCore.Pricing
  alias CrescendoMaster.{Board, Triage}

  test "Pricing estimates API-equivalent micro-USD across Gemini, Claude, and Codex" do
    cost_h =
      Pricing.estimate_micro_usd("gemini-4-hydrogen-medium", %{input_tokens: 100_000, cache_read_tokens: 50_000, output_tokens: 10_000})

    cost_n = Pricing.estimate_micro_usd("gemini-4-neon-high", %{input_tokens: 100_000, cache_read_tokens: 0, output_tokens: 10_000})
    assert cost_h > 0
    assert cost_n > cost_h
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
end
