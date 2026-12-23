defmodule CrescendoMaster.ReportCardCycleTest do
  use CrescendoMaster.DataCase, async: false

  alias CrescendoMaster.{Board, MCPServer, ReportCardRunner}

  setup do
    tmp = Path.join(System.tmp_dir!(), "crescendo_rc_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)

    {:ok, project} =
      Board.upsert_project(%{
        id: "metalrain",
        name: "MetalRain",
        repo_slug: "ahammer/metalrain",
        default_branch: "main",
        config_json: %{
          "delivery_mode" => "github_pr",
          "report_card" => %{
            "enabled" => true,
            "batch_size" => 5,
            "max_cycle_hours" => 4.0,
            "max_attempts" => 3,
            "cooldown_cycles" => 2,
            "max_per_category" => 2,
            "category_caps" => %{"architecture_modularization" => 1},
            "publish_path" => "docs/project-report-card.md",
            "publish_to_main" => true,
            "probes" => [
              %{"name" => "gpu_check", "command" => "echo ok"},
              %{"name" => "docs_check", "command" => "echo fail"}
            ]
          }
        }
      })

    {:ok, tmp: tmp, project: project}
  end

  test "select_balanced_batch enforces category caps, disjoint paths, and 2-cycle retired cooldown", %{project: project} do
    cfg = ReportCardRunner.config(project)

    retired = [
      %CrescendoMaster.Schema.WorkItem{key: "CR-1", title: "Fix flaky GPU probe", state: "retired"}
    ]

    proposals = [
      %{
        "title" => "Modularize file A",
        "category" => "architecture_modularization",
        "touched_paths" => ["src/a.rs"],
        "composite_score" => 4.9
      },
      %{
        "title" => "Modularize file B (should hit cap=1)",
        "category" => "architecture_modularization",
        "touched_paths" => ["src/b.rs"],
        "composite_score" => 4.8
      },
      %{
        "title" => "Fix flaky GPU probe",
        "category" => "correctness_tests",
        "touched_paths" => ["src/gpu.rs"],
        "composite_score" => 4.7
      },
      %{
        "title" => "Fix startup latency",
        "category" => "performance_budgets",
        "touched_paths" => ["src/startup.rs"],
        "composite_score" => 4.6
      },
      %{
        "title" => "Overlapping startup tweak",
        "category" => "debt_cruft",
        "touched_paths" => ["src/startup.rs"],
        "composite_score" => 4.5
      },
      %{
        "title" => "Fix Sandbox inspector speech",
        "category" => "sandbox_ux_dx",
        "touched_paths" => ["src/inspector.rs"],
        "composite_score" => 4.4
      }
    ]

    res = ReportCardRunner.select_balanced_batch(proposals, [], [], retired, cfg)
    titles = Enum.map(res.selected, & &1["title"])

    assert titles == ["Modularize file A", "Fix startup latency", "Fix Sandbox inspector speech"]
    skip_reasons = Map.new(res.skipped, &{&1.title, &1.reason})
    assert skip_reasons["Modularize file B (should hit cap=1)"] == "category_cap_reached:architecture_modularization"
    assert skip_reasons["Fix flaky GPU probe"] == "retired_cooldown"
    assert skip_reasons["Overlapping startup tweak"] == "overlapping_touched_paths"
  end

  test "report card supports showcase_games category, project focus, and custom context_docs", %{tmp: tmp} do
    File.mkdir_p!(Path.join(tmp, "docs/games"))
    File.write!(Path.join(tmp, "docs/games/README.md"), "# Showcase Games\nCastle Attack and Dig\n")

    {:ok, project} =
      Board.upsert_project(%{
        id: "metalrain-focus",
        name: "MetalRain Focus",
        repo_slug: "ahammer/metalrain",
        default_branch: "main",
        config_json: %{
          "delivery_mode" => "github_pr",
          "report_card" => %{
            "enabled" => true,
            "batch_size" => 8,
            "max_per_category" => 3,
            "category_caps" => %{"showcase_games" => 2, "correctness_tests" => 1},
            "focus" => "Release Sandbox with approachability and bar-raise showcase games.",
            "context_docs" => [
              %{"label" => "Showcase Guide", "path" => "docs/games/README.md", "max_chars" => 1000}
            ],
            "probes" => [%{"name" => "docs_check", "command" => "echo ok"}]
          }
        }
      })

    parent = self()

    probe_runner = fn _p, _ws, ev_dir, _env ->
      %{"status" => "passed", "exit_code" => 0, "duration_ms" => 5, "summary" => "ok", "log_path" => Path.join(ev_dir, "p.log")}
    end

    agent_runner = fn _proj, _ws, prompt, _sr ->
      send(parent, {:captured_prompt, prompt})

      {:ok,
       %{
         "summary" => "Focused showcase + approachability batch",
         "ratings" => [%{"area" => "showcase.games", "status" => "yellow", "observed" => "ok", "gap" => "opening"}],
         "report_card_markdown" => "# Focused RC\n",
         "proposals" => [
           %{
             "title" => "Improve Castle Attack opening shot readability",
             "category" => "showcase_games",
             "touched_paths" => ["content/games/castle-attack/keep-sight.mrgraph"],
             "description" => "Raise Castle Attack opening clarity",
             "acceptance_criteria" => "Opening action is unmistakable",
             "complexity" => "standard",
             "risk" => "low",
             "platform" => "linux",
             "required_capabilities" => [],
             "composite_score" => 4.9,
             "rationale" => "Bar-raise showcase opening"
           }
         ]
       }}
    end

    publisher = fn _p, _c, _ws, _sha, _md, _cfg -> {:ok, "cafebabe"} end

    assert {:ok, res} =
             ReportCardRunner.run_cycle_report_card(project,
               state_root: tmp,
               workspace: tmp,
               open_prs: [],
               probe_runner: probe_runner,
               agent_runner: agent_runner,
               publisher: publisher
             )

    assert_received {:captured_prompt, prompt}
    assert String.contains?(prompt, "Release Sandbox with approachability and bar-raise showcase games.")
    assert String.contains?(prompt, "## Showcase Guide (`docs/games/README.md`)")
    assert String.contains?(prompt, "Castle Attack and Dig")
    assert String.contains?(prompt, "IMPACT & ANTI-BUSYWORK BAR")
    assert String.contains?(prompt, "`correctness_tests` <= 1")
    assert [created] = res.created
    assert created.category == "showcase_games"
  end

  test "full cycle lifecycle: draining -> report_card -> executing -> 4h timeout closes PRs -> next report card enforces cooldown",
       %{tmp: tmp, project: project} do
    # 1. Pre-cycle legacy item drains first before Cycle 1 starts
    {:ok, legacy} = Board.create_work_item(%{project_id: project.id, title: "Legacy item", state: "in_progress"})
    assert {:draining, 1} = ReportCardRunner.evaluate_cycle_health(project)

    {:ok, _} = Board.update_work_item(legacy, %{state: "done"})
    assert {:ready_for_new_cycle, nil} = ReportCardRunner.evaluate_cycle_health(project)

    # 2. Run Cycle 1 Report Card with mocked probes, agent, and publisher
    t0 = ~U[2026-12-12 00:00:00.000000Z]

    probe_runner = fn probe, _ws, ev_dir, _env ->
      status = if probe["name"] == "gpu_check", do: "passed", else: "failed"

      %{
        "status" => status,
        "exit_code" => if(status == "passed", do: 0, else: 1),
        "duration_ms" => 42,
        "summary" => status,
        "log_path" => Path.join(ev_dir, "p.log")
      }
    end

    agent_runner = fn _proj, _ws, _prompt, _sr ->
      {:ok,
       %{
         "summary" => "Cycle 1 found 1 doc contract failure and startup bottleneck",
         "ratings" => %{
           "engine.budgets" => %{"status" => "red", "observed" => "9.4s cold startup", "gap" => "shader prep"},
           "sandbox.workflow" => %{"status" => "yellow", "observed" => "orphan doc", "gap" => "docs check"}
         },
         "report_card_markdown" => "# Updated Report Card\nCycle 1 live assessment.\n",
         "proposals" => [
           %{
             "title" => "Fix orphan screenshot README doc failure",
             "category" => "debt_cruft",
             "touched_paths" => ["docs/references/README.md"],
             "description" => "Resolve docs check orphan",
             "acceptance_criteria" => "cargo xtask docs check passes",
             "complexity" => "routine",
             "risk" => "low",
             "platform" => "linux",
             "required_capabilities" => [],
             "composite_score" => 4.8,
             "rationale" => "Live docs_check probe failed"
           },
           %{
             "title" => "Cut Rolling Hills cold startup",
             "category" => "performance_budgets",
             "touched_paths" => ["crates/world/src/startup.rs"],
             "description" => "Optimize startup",
             "acceptance_criteria" => "Faster startup",
             "complexity" => "complex",
             "risk" => "normal",
             "platform" => "linux",
             "required_capabilities" => ["gpu"],
             "composite_score" => 4.6,
             "rationale" => "engine.budgets red"
           }
         ]
       }}
    end

    publisher = fn _proj, _cycle, _ws, _sha, _md, _cfg -> {:ok, "deadbeef1234"} end

    assert {:ok, res} =
             ReportCardRunner.run_cycle_report_card(project,
               state_root: tmp,
               workspace: tmp,
               now: t0,
               open_prs: [],
               probe_runner: probe_runner,
               agent_runner: agent_runner,
               publisher: publisher
             )

    assert res.cycle.cycle_number == 1
    assert res.cycle.state == "executing"
    assert res.published_sha == "deadbeef1234"
    assert length(res.created) == 2
    assert res.cycle.metrics["probe_pass_count"] == 1
    assert res.cycle.metrics["probe_fail_count"] == 1

    # Verify MCP crescendo_cycle_status exposes structured cycle & report card
    st = %{initialized: true, operator: false, state_root: tmp}

    {reply, _} =
      MCPServer.handle(
        %{
          "jsonrpc" => "2.0",
          "id" => 10,
          "method" => "tools/call",
          "params" => %{"name" => "crescendo_cycle_status", "arguments" => %{"project_id" => "metalrain"}}
        },
        st
      )

    assert reply["result"]["isError"] == false
    [first_cycle | _] = reply["result"]["structuredContent"].cycles
    assert first_cycle.cycle_number == 1
    assert first_cycle.report_card.published_sha == "deadbeef1234"

    # 3. Complete item 1, leave item 2 stuck with an open PR, advance clock past 4h deadline
    [item1, item2] = res.created
    {:ok, _} = Board.update_work_item(item1, %{state: "done"})
    {:ok, _} = Board.update_work_item(item2, %{state: "in_progress", pr_number: 9999})

    assert {:executing, _} = ReportCardRunner.evaluate_cycle_health(project, now: DateTime.add(t0, 3600, :second))

    parent = self()

    closer = fn repo, pr, msg ->
      send(parent, {:closed_pr, repo, pr, msg})
      :ok
    end

    assert {:closed, timed_out_cycle} =
             ReportCardRunner.evaluate_cycle_health(project,
               now: DateTime.add(t0, 4 * 3600 + 60, :second),
               pr_closer: closer
             )

    assert timed_out_cycle.state == "timed_out"
    assert timed_out_cycle.metrics["items_done"] == 1
    assert timed_out_cycle.metrics["items_retired"] == 1
    assert timed_out_cycle.metrics["items_timed_out"] == 1
    assert_received {:closed_pr, "ahammer/metalrain", 9999, _}

    # 4. Retired item is now on 2-cycle cooldown
    cooldown = Board.recent_retired_cycle_items(project.id, 2)
    assert Enum.map(cooldown, & &1.key) == [item2.key]
    assert {:ready_for_new_cycle, nil} = ReportCardRunner.evaluate_cycle_health(project)
  end

  test "GitHubPR.merge_pr serializes per repo and retries transient base-branch races" do
    tmp = Path.join(System.tmp_dir!(), "crescendo_gh_merge_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)

    counter = Path.join(tmp, "count")
    fake_gh = Path.join(tmp, "gh")

    File.write!(fake_gh, """
    #!/usr/bin/env bash
    n=$(cat "#{counter}" 2>/dev/null || echo 0)
    n=$((n + 1))
    echo "$n" > "#{counter}"
    if [ "$n" -eq 1 ]; then
      echo "GraphQL: Base branch was modified. Review and try the merge again." >&2
      exit 1
    fi
    exit 0
    """)

    File.chmod!(fake_gh, 0o755)

    assert :ok =
             CrescendoMaster.GitHubPR.merge_pr("ahammer/metalrain", 1234,
               gh_command: fake_gh,
               merge_retries: 2,
               merge_retry_delay_ms: 10
             )

    assert String.trim(File.read!(counter)) == "2"
  end

  test "ReportCardRunner cleans stale evidence_dir, uses dedicated report_card slot, and runs parallel_group probes concurrently" do
    tmp = Path.join(System.tmp_dir!(), "crescendo_rc_par_#{System.unique_integer([:positive])}")
    repo = Path.join(tmp, "repo")
    File.mkdir_p!(Path.join(repo, "docs"))
    File.write!(Path.join(repo, "docs/charter.md"), "# Charter\n")
    on_exit(fn -> File.rm_rf(tmp) end)

    stale_dir = Path.join([tmp, "evidence", "parproj", "cycles", "cycle-1", "perf"])
    File.mkdir_p!(stale_dir)
    File.write!(Path.join(stale_dir, "stale.txt"), "old")

    {:ok, project} =
      Board.upsert_project(%{
        id: "parproj",
        name: "Parallel Probe Proj",
        repo_slug: "o/r",
        config_json: %{
          "env" => %{"CARGO_TARGET_DIR" => "/tmp/target/slot-${CRESCENDO_SLOT}"},
          "report_card" => %{
            "enabled" => true,
            "batch_size" => 25,
            "max_per_category" => 6,
            "publish_to_main" => false,
            "probes" => [
              %{"name" => "p1", "command" => "true", "parallel_group" => "fast"},
              %{"name" => "p2", "command" => "true", "parallel_group" => "fast"},
              %{"name" => "gpu", "command" => "true"}
            ]
          }
        }
      })

    parent = self()

    probe_runner = fn probe, _ws, ev_dir, env ->
      send(parent, {:probe_ran, probe["name"], self(), File.exists?(Path.join(ev_dir, "perf/stale.txt")), env})
      %{"status" => "passed", "duration_ms" => 5, "summary" => "ok"}
    end

    agent_runner = fn _proj, _ws, _prompt, _sr ->
      {:ok, %{"summary" => "ok", "ratings" => %{}, "report_card_markdown" => "# RC\n", "proposals" => []}}
    end

    assert {:ok, _res} =
             ReportCardRunner.run_cycle_report_card(project,
               state_root: tmp,
               workspace: repo,
               probe_runner: probe_runner,
               agent_runner: agent_runner,
               open_prs: []
             )

    assert_received {:probe_ran, "p1", pid1, false, env1}
    assert_received {:probe_ran, "p2", pid2, false, _env2}
    assert_received {:probe_ran, "gpu", _pid3, false, _env3}
    assert pid1 != pid2
    assert env1["CRESCENDO_SLOT"] == "report_card"
    assert env1["CARGO_TARGET_DIR"] == "/tmp/target/slot-report_card"
    assert ReportCardRunner.config(project).frontier_enabled == true
    assert CrescendoMaster.Routing.PolicyState.frontier_status(tmp).enabled == false
  end

  test "Board.model_cost_breakdown computes cost per landed task and token efficiency per model" do
    {:ok, proj} = Board.upsert_project(%{id: "costproj", name: "Cost Proj", repo_slug: "o/r"})

    {:ok, item1} =
      Board.create_work_item(%{
        project_id: proj.id,
        title: "Astra task 1",
        state: "done",
        author_provider: "codex",
        author_model: "gpt-6.3-astra"
      })

    {:ok, item2} =
      Board.create_work_item(%{
        project_id: proj.id,
        title: "Carbon task 1",
        state: "done",
        author_provider: "agy",
        author_model: "gemini-4-carbon-medium"
      })

    {:ok, r1} =
      Board.create_run(%{
        work_item_id: item1.id,
        project_id: proj.id,
        node_id: "linux-main",
        node_os: "linux",
        role: "delivery",
        provider: "codex",
        pool_id: "codex",
        model: "gpt-6.3-astra",
        effort: "medium"
      })

    {:ok, _} =
      Board.finish_run(r1, %{
        status: "ok",
        input_tokens: 100_000,
        output_tokens: 10_000,
        estimated_cost_usd_micro: 450_000
      })

    {:ok, r2} =
      Board.create_run(%{
        work_item_id: item2.id,
        project_id: proj.id,
        node_id: "linux-main",
        node_os: "linux",
        role: "delivery",
        provider: "agy",
        pool_id: "agy:gemini",
        model: "gemini-4-carbon-medium",
        effort: "medium"
      })

    {:ok, _} =
      Board.finish_run(r2, %{
        status: "ok",
        input_tokens: 200_000,
        output_tokens: 20_000,
        estimated_cost_usd_micro: 1_200_000
      })

    rows = Board.model_cost_breakdown(hours: 24)
    astra = Enum.find(rows, &(&1.model == "gpt-6.3-astra"))
    carbon = Enum.find(rows, &(&1.model == "gemini-4-carbon-medium"))

    assert astra.tasks_landed == 1
    assert astra.cost_per_landed_task_usd == 0.45
    assert astra.tokens_per_run == 110_000
    assert carbon.tasks_landed == 1
    assert carbon.cost_per_landed_task_usd == 1.2
  end
end
