defmodule CrescendoMaster.SchedulerFanOutOrchestratorTest do
  use CrescendoMaster.DataCase, async: false

  alias CrescendoMaster.{Board, Governor, Orchestrator, QuietWindow, Scheduling}
  alias CrescendoMaster.Cluster.{FanOut, LeaseManager, NodeRegistry, Scheduler}

  test "QuietWindow evaluates idle, preparing, and active phases" do
    win = %{start: "03:00", end: "04:00", utc_offset_hours: 0, drain_minutes: 30}
    assert QuietWindow.observe(win, ~U[2026-12-11 02:00:00Z]).phase == :idle
    assert QuietWindow.observe(win, ~U[2026-12-11 02:45:00Z]).phase == :preparing
    assert QuietWindow.observe(win, ~U[2026-12-11 03:15:00Z]).phase == :active
    assert QuietWindow.observe(win, ~U[2026-12-11 04:00:00Z]).phase == :idle
  end

  test "Scheduling enforces project weights and global research exclusivity" do
    sched = Scheduling.new(2, [{"heavy", 3, nil, "project"}, {"light", 1, nil, "global"}])
    sched = sched |> Scheduling.report_demand("heavy", 2) |> Scheduling.report_demand("light", 2)

    # Heavy goes first due to higher weight (lower initial pass 1/3 < 1)
    assert {:wait, _, _} = Scheduling.acquire(sched, "light", "L1", :delivery, 0)
    assert {:ok, sched} = Scheduling.acquire(sched, "heavy", "H1", :delivery, 0)

    # Global research reserves cluster while busy
    assert {:wait, "waiting for cluster idle for global research", sched} =
             Scheduling.acquire(sched, "light", "R1", :research, 1_000)

    # Once H1 releases, global research acquires exclusively
    sched = Scheduling.release(sched, "heavy", "H1")
    assert {:ok, sched} = Scheduling.acquire(sched, "light", "R1", :research, 2_000)
    assert {:wait, _, _} = Scheduling.acquire(sched, "heavy", "H2", :delivery, 3_000)
  end

  test "Cluster.Scheduler matches OS/capabilities, pools overflow, and scopes QuietWindow per node" do
    linux = %{
      node_id: "linux-main",
      os: "linux",
      status: :online,
      slots: 2,
      priority: 100,
      capabilities: ["linux", "gpu", "vulkan"],
      locks: %{"gpu" => 1},
      held_locks: %{},
      providers: %{"agy" => %{"available" => true}},
      active_leases: MapSet.new()
    }

    mac = %{
      node_id: "mac-studio",
      os: "macos",
      status: :online,
      slots: 2,
      priority: 50,
      capabilities: ["macos", "metal", "xcode"],
      locks: %{},
      held_locks: %{},
      providers: %{"agy" => %{"available" => true}},
      active_leases: MapSet.new()
    }

    win_offline = %{
      node_id: "win-desktop",
      os: "windows",
      status: :offline,
      slots: 2,
      priority: 50,
      capabilities: ["windows", "msvc"],
      locks: %{},
      held_locks: %{},
      providers: %{},
      active_leases: MapSet.new()
    }

    nodes = [linux, mac, win_offline]

    # OS-pinned routing
    assert {:ok, %{node_id: "mac-studio"}} = Scheduler.select_from_nodes(nodes, platform: "macos", capabilities: ["xcode"])
    assert {:wait, _} = Scheduler.select_from_nodes(nodes, platform: "windows")

    # General compute pooling prefers linux-main (priority 100), overflows to mac-studio when linux is full
    assert {:ok, %{node_id: "linux-main"}} = Scheduler.select_from_nodes(nodes, platform: "any")
    linux_full = %{linux | active_leases: MapSet.new(["l1", "l2"])}
    assert {:ok, %{node_id: "mac-studio"}} = Scheduler.select_from_nodes([linux_full, mac], platform: "any")

    # Per-node Quiet Window on linux-main does NOT block mac-studio for OS-agnostic work
    qw = %{"linux-main" => %{start: "03:00", end: "04:00", utc_offset_hours: 0, drain_minutes: 30}}

    assert {:ok, %{node_id: "mac-studio"}} =
             Scheduler.select_from_nodes(nodes, platform: "any", quiet_windows: qw, now: ~U[2026-12-11 02:45:00Z])

    assert {:ok, %{node_id: "linux-main"}} =
             Scheduler.select_from_nodes(nodes, platform: "linux", quiet_task: true, quiet_windows: qw, now: ~U[2026-12-11 03:15:00Z])
  end

  test "FanOut runs best-effort 3-OS verification matrix and Orchestrator auto-merges after distinct-family review" do
    tmp = Path.join(System.tmp_dir!(), "crescendo_fanout_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)

    reg = start_supervised!({NodeRegistry, name: :"reg_fo_#{System.unique_integer([:positive])}"})
    lm = start_supervised!({LeaseManager, name: :"lm_fo_#{System.unique_integer([:positive])}", registry: reg})

    {:ok, _} =
      NodeRegistry.register_node(
        %{
          node_id: "linux-main",
          transport: :local,
          os: "linux",
          slots: 2,
          priority: 100,
          capabilities: ["linux", "vulkan"],
          workspace_root: tmp
        },
        reg
      )

    {:ok, project} =
      Board.upsert_project(%{
        id: "metalrain",
        name: "MetalRain",
        repo_slug: "ahammer/metalrain",
        autopilot_merge: true,
        config_json: %{
          "verification" => %{
            "matrix" => [
              %{"platform" => "linux", "command" => "echo linux_tests_green"},
              %{"platform" => "macos", "command" => "echo mac_tests_green"},
              %{"platform" => "windows", "command" => "echo win_tests_green"}
            ]
          }
        }
      })

    {:ok, item} =
      Board.create_work_item(%{
        project_id: project.id,
        title: "Add cross-platform shader",
        complexity: "standard",
        risk: "normal",
        state: "verifying",
        pr_number: 42,
        pr_head_sha: "deadbeef1234",
        author_provider: "agy",
        author_model: "gemini-4-carbon-medium",
        author_family: "gemini"
      })

    review_runner = fn route, _item, matrix_res ->
      assert route.family != :gemini
      assert Enum.any?(matrix_res.results, &(&1.platform == "linux" and &1.status == "passed"))
      assert Enum.any?(matrix_res.results, &(&1.platform == "macos" and &1.status == "skipped_offline"))
      {:ok, %{"verdict" => "approve", "summary" => "Looks clean; Linux passed, macOS/Windows skipped offline"}}
    end

    assert {:ok, %{decision: :merged, info: %{skipped_platforms: skipped}, matrix: matrix}} =
             Orchestrator.verify_and_review(item, registry: reg, lease_manager: lm, review_runner: review_runner)

    assert Enum.sort(skipped) == ["macos", "windows"]
    md = FanOut.format_markdown(matrix)
    assert String.contains?(md, "SKIPPED (offline)")
    assert String.contains?(md, "echo linux_tests_green")
    assert Board.get_work_item(item.key).state == "done"
  end

  test "Governor integrates Scheduling + NodeRegistry + drain" do
    reg = start_supervised!({NodeRegistry, name: :"reg_gov_#{System.unique_integer([:positive])}"})
    {:ok, _} = NodeRegistry.register_node(%{node_id: "linux-main", transport: :local, os: "linux", slots: 2, priority: 100}, reg)

    gov = start_supervised!({Governor, name: :"gov_#{System.unique_integer([:positive])}", registry: reg})
    assert {:ok, %{node_id: "linux-main"}} = Governor.acquire("demo", "CR-1", :delivery, [platform: "linux"], gov)
    assert :ok = Governor.set_drain(true, "maintenance", gov)
    assert {:wait, "maintenance"} = Governor.acquire("demo", "CR-2", :delivery, [platform: "linux"], gov)
    assert :ok = Governor.set_drain(false, nil, gov)
    Governor.release("demo", "CR-1", gov)
    assert Governor.snapshot(gov).draining == false
  end

  test "FanOut waits for an online-but-busy Linux node to free a slot while skipping offline macOS immediately" do
    tmp = Path.join(System.tmp_dir!(), "crescendo_fanout_wait_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)

    reg = start_supervised!({NodeRegistry, name: :"reg_wait_#{System.unique_integer([:positive])}"})
    lm = start_supervised!({LeaseManager, name: :"lm_wait_#{System.unique_integer([:positive])}", registry: reg})

    {:ok, _} =
      NodeRegistry.register_node(
        %{
          node_id: "linux-busy",
          transport: :local,
          os: "linux",
          slots: 1,
          priority: 100,
          capabilities: ["linux"],
          workspace_root: tmp
        },
        reg
      )

    # Occupy the only slot on linux-busy, then release it after 60ms
    {:ok, _} = NodeRegistry.reserve_slot("linux-busy", "busy-lease-1", [], reg)

    Task.start(fn ->
      Process.sleep(60)
      NodeRegistry.release_slot("linux-busy", "busy-lease-1", reg)
    end)

    {:ok, project} =
      Board.upsert_project(%{
        id: "wait-proj",
        name: "WaitProj",
        repo_slug: "ahammer/wait-proj",
        autopilot_merge: true,
        config_json: %{}
      })

    {:ok, item} =
      Board.create_work_item(%{
        project_id: project.id,
        title: "Verify slot wait",
        state: "verifying",
        pr_head_sha: "abc12345"
      })

    targets = [
      %{platform: "linux", command: "echo linux_waited_and_passed"},
      %{platform: "macos", command: "echo mac_offline"}
    ]

    assert {:ok, res} =
             FanOut.run_matrix(item, "abc12345", targets,
               registry: reg,
               lease_manager: lm,
               slot_wait_ms: 2_000,
               slot_poll_ms: 20
             )

    linux_res = Enum.find(res.results, &(&1.platform == "linux"))
    mac_res = Enum.find(res.results, &(&1.platform == "macos"))
    assert linux_res.status == "passed"
    assert mac_res.status == "skipped_offline"
  end

  test "Orchestrator derives GPU locks and complexity-scaled delivery timeouts" do
    project = %{
      config_json: %{
        "delivery" => %{"timeout_ms" => 1_800_000, "complex_timeout_ms" => 3_600_000}
      }
    }

    cpu_item = %CrescendoMaster.Schema.WorkItem{
      complexity: "standard",
      category: "sandbox_ux_dx",
      required_capabilities: []
    }

    gpu_item = %CrescendoMaster.Schema.WorkItem{
      complexity: "standard",
      category: "rendering_simulation",
      required_capabilities: ["gpu", "vulkan"]
    }

    complex_cpu_item = %CrescendoMaster.Schema.WorkItem{
      complexity: "complex",
      category: "sandbox_ux_dx",
      required_capabilities: []
    }

    assert Orchestrator.required_locks_for(cpu_item) == []
    assert Orchestrator.required_locks_for(gpu_item) == ["gpu"]
    assert Orchestrator.delivery_timeout_ms(project, cpu_item) == 1_800_000
    assert Orchestrator.delivery_timeout_ms(project, gpu_item) == 3_600_000
    assert Orchestrator.delivery_timeout_ms(project, complex_cpu_item) == 3_600_000
  end
end
