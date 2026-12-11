defmodule CrescendoMaster.BoardTest do
  use CrescendoMaster.DataCase, async: false

  alias CrescendoMaster.Board

  setup do
    {:ok, project} =
      Board.upsert_project(%{
        id: "metalrain",
        name: "MetalRain",
        repo_slug: "ahammer/metalrain",
        autopilot_merge: true,
        auto_promote_min_score: 4.0
      })

    {:ok, project: project}
  end

  test "two-lane intake defaults operator items to ready and research items to inbox", %{project: p} do
    {:ok, op_item} = Board.create_work_item(%{project_id: p.id, title: "Fix Metal resize crash", platform: "macos"})
    assert op_item.state == "ready"
    assert String.starts_with?(op_item.key, "CR-")

    {:ok, research_item} =
      Board.create_work_item(%{project_id: p.id, source: "research", title: "Optimize shader cache", risk: "normal"})

    assert research_item.state == "inbox"

    # Low scorecard keeps it in inbox
    {:ok, %{promoted: false, work_item: still_inbox}} =
      Board.record_scorecard(research_item, %{origin: "research", impact: 2, confidence: 2, effort: 4, alignment: 2})

    assert still_inbox.state == "inbox"

    # High scorecard auto-promotes non-high-risk inbox item to ready
    {:ok, %{promoted: true, work_item: promoted}} =
      Board.record_scorecard(still_inbox, %{origin: "council", impact: 5, confidence: 5, effort: 2, alignment: 5})

    assert promoted.state == "ready"
    assert promoted.priority_score >= 4.0
  end

  test "DAG dependencies prevent cycles and gate dispatchable items", %{project: p} do
    {:ok, a} = Board.create_work_item(%{project_id: p.id, title: "Base schema"})
    {:ok, b} = Board.create_work_item(%{project_id: p.id, title: "Consumer feature", depends_on: [a.key]})

    # Cycle rejected
    assert {:error, :dependency_cycle} = Board.add_dependency(a, b)
    assert {:error, :dependency_cycle} = Board.add_dependency(a, a)

    # Only A is dispatchable until A completes
    assert Enum.map(Board.dispatchable_items(p.id), & &1.key) == [a.key]

    {:ok, _} = Board.update_work_item(a, %{state: "done"})
    assert Enum.map(Board.dispatchable_items(p.id), & &1.key) == [b.key]
  end

  test "search and cycle_summary aggregate runs, reviews, and OS matrix results", %{project: p} do
    {:ok, item} = Board.create_work_item(%{project_id: p.id, title: "Windows DX12 swapchain", platform: "windows"})
    assert [found] = Board.list_work_items(search: "DX12")
    assert found.key == item.key

    {:ok, run} =
      Board.create_run(%{
        work_item_id: item.id,
        project_id: p.id,
        node_id: "win-desktop",
        node_os: "windows",
        role: "delivery",
        provider: "agy",
        pool_id: "agy:gemini",
        model: "gemini-4-carbon-medium"
      })

    {:ok, _} = Board.finish_run(run, %{status: "ok", input_tokens: 1_000, output_tokens: 500})

    {:ok, _} =
      Board.record_verification_matrix(
        %{work_item_id: item.id, pr_head_sha: "abc123", status: "passed", target_platforms: ["linux", "macos", "windows"]},
        [
          %{platform: "linux", node_id: "linux-main", status: "passed", summary: "ok"},
          %{platform: "macos", status: "skipped_offline", summary: "offline"},
          %{platform: "windows", node_id: "win-desktop", status: "passed", summary: "ok"}
        ]
      )

    summary = Board.cycle_summary(hours: 24)
    assert summary.runs_total == 1
    assert summary.by_provider["agy"].ok == 1
    assert summary.os_matrix["macos"].skipped_offline == 1
    assert summary.os_matrix["windows"].passed == 1
  end
end
