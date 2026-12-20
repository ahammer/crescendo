defmodule CrescendoMaster.DiskHygieneTest do
  use CrescendoMaster.DataCase, async: false

  alias CrescendoMaster.{Board, DiskHygiene, Governor}
  alias CrescendoMaster.Cluster.{NodeRegistry, Scheduler}

  @png_bytes <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0::640>>

  setup do
    tmp = Path.join(System.tmp_dir!(), "crescendo_hygiene_#{System.unique_integer([:positive])}")
    ws_root = Path.join(tmp, "workspaces")
    File.mkdir_p!(ws_root)
    Application.put_env(:crescendo_master, :state_root, tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)

    {:ok, _} = Board.upsert_project(%{id: "metalrain", name: "MetalRain", repo_slug: "ahammer/metalrain"})
    {:ok, tmp: tmp, ws_root: ws_root}
  end

  test "sweeps terminal workspaces, strips ELF binaries from evidence, prunes 48h artifacts/transcripts, and caps idle cargo slots", %{
    tmp: tmp,
    ws_root: ws_root
  } do
    now = DateTime.utc_now()
    old_unix = DateTime.to_unix(now, :second) - 50 * 3600

    # 1. Terminal workspace vs preserved report_card workspace
    {:ok, done_item} = Board.create_work_item(%{project_id: "metalrain", title: "Finished task", state: "done"})
    term_ws = Path.join(ws_root, "metalrain_#{done_item.key}")
    rc_ws = Path.join(ws_root, "metalrain_report_card")
    File.mkdir_p!(term_ws)
    File.write!(Path.join(term_ws, "README.md"), "done")
    File.mkdir_p!(rc_ws)
    File.write!(Path.join(rc_ws, "README.md"), "keep")

    # 2. Evidence: old cycle dir (50h old) + recent dir with large ELF binary + PNG
    old_cycle_dir = Path.join([tmp, "evidence", "metalrain", "cycles", "cycle-1"])
    File.mkdir_p!(old_cycle_dir)
    File.write!(Path.join(old_cycle_dir, "probe.log"), "old")
    File.touch!(old_cycle_dir, old_unix)

    fresh_ev_dir = Path.join([tmp, "evidence", "metalrain", "CR-fresh"])
    File.mkdir_p!(fresh_ev_dir)
    elf_path = Path.join(fresh_ev_dir, "head-sandbox")
    png_path = Path.join(fresh_ev_dir, "render.png")
    File.write!(elf_path, <<0x7F, "ELF">> <> :binary.copy(<<0>>, 2 * 1_048_576))
    File.write!(png_path, @png_bytes)

    # 3. Expired artifact (DB + file) vs fresh artifact
    art_dir = Path.join([tmp, "artifacts", "lease_old"])
    File.mkdir_p!(art_dir)
    expired_file = Path.join(art_dir, "art_exp_shot.png")
    File.write!(expired_file, @png_bytes)

    {:ok, _} =
      Board.record_artifact(%{
        uid: "art_exp",
        project_id: "metalrain",
        node_id: "linux-main",
        filename: "shot.png",
        content_type: "image/png",
        byte_size: byte_size(@png_bytes),
        storage_path: "lease_old/art_exp_shot.png",
        sha256: "abc1",
        captured_at: DateTime.add(now, -50 * 3600, :second),
        expires_at: DateTime.add(now, -2 * 3600, :second)
      })

    fresh_art_dir = Path.join([tmp, "artifacts", "lease_fresh"])
    File.mkdir_p!(fresh_art_dir)
    fresh_art_file = Path.join(fresh_art_dir, "art_fresh_shot.png")
    File.write!(fresh_art_file, @png_bytes)

    {:ok, _} =
      Board.record_artifact(%{
        uid: "art_fresh",
        project_id: "metalrain",
        node_id: "linux-main",
        filename: "shot.png",
        content_type: "image/png",
        byte_size: byte_size(@png_bytes),
        storage_path: "lease_fresh/art_fresh_shot.png",
        sha256: "abc2",
        captured_at: now,
        expires_at: DateTime.add(now, 48 * 3600, :second)
      })

    # 4. Old transcript (>48h) vs fresh transcript
    tr_dir = Path.join(tmp, "transcripts")
    File.mkdir_p!(tr_dir)
    old_tr = Path.join(tr_dir, "run_old.jsonl")
    fresh_tr = Path.join(tr_dir, "run_fresh.jsonl")
    File.write!(old_tr, "{}\n")
    File.touch!(old_tr, old_unix)
    File.write!(fresh_tr, "{}\n")

    # 5. Cargo target: orphan debug/ + idle slot-0 with incremental dir
    orphan_debug = Path.join([tmp, "cargo-target", "debug"])
    slot0_inc = Path.join([tmp, "cargo-target", "metalrain", "slot-0", "debug", "incremental"])
    File.mkdir_p!(orphan_debug)
    File.write!(Path.join(orphan_debug, "stale.o"), :binary.copy(<<0>>, 4_096))
    File.mkdir_p!(slot0_inc)
    File.write!(Path.join(slot0_inc, "dep.bin"), :binary.copy(<<0>>, 4_096))

    # 6. Old DB progress_sample (>48h)
    {:ok, _} = Board.record_progress_sample(%{observed_at: DateTime.add(now, -50 * 3600, :second), active_leases: 1})

    reg = start_supervised!({NodeRegistry, name: :"reg_hyg_#{System.unique_integer([:positive])}"})
    gov = start_supervised!({Governor, name: :"gov_hyg_#{System.unique_integer([:positive])}", registry: reg, slots: 2})

    fake_disk = fn _path ->
      {:ok,
       %{
         mount: "/",
         total_bytes: 1_000 * 1_073_741_824,
         used_bytes: 250 * 1_073_741_824,
         free_bytes: 750 * 1_073_741_824,
         used_percent: 25.0,
         observed_at: DateTime.to_iso8601(now)
       }}
    end

    hyg =
      start_supervised!(
        {DiskHygiene,
         name: :"hyg_#{System.unique_integer([:positive])}",
         state_root: tmp,
         workspace_root: ws_root,
         registry: reg,
         governor: gov,
         auto_tick: false,
         disk_stat_fun: fake_disk,
         hygiene: %{strip_evidence_binaries_mb: 1}}
      )

    assert {:ok, stats} = DiskHygiene.run_sweep([], hyg)
    assert stats.pressure == :ok
    assert stats.workspaces_removed == 1
    assert stats.evidence_dirs_removed == 1
    assert stats.evidence_binaries_stripped == 1
    assert stats.artifacts_removed >= 1
    assert stats.transcripts_removed == 1
    assert stats.cargo_slots_pruned >= 2
    assert stats.db_rows_pruned >= 1

    refute File.exists?(term_ws)
    assert File.dir?(rc_ws)
    refute File.exists?(old_cycle_dir)
    refute File.exists?(elf_path)
    assert File.regular?(png_path)
    refute File.exists?(expired_file)
    assert File.regular?(fresh_art_file)
    assert Board.get_artifact_by_uid("art_exp") == nil
    assert Board.get_artifact_by_uid("art_fresh") != nil
    refute File.exists?(old_tr)
    assert File.regular?(fresh_tr)
    refute File.exists?(slot0_inc)
    # Progress sample was recorded during sweep while old one was pruned
    assert length(Board.list_progress_samples(hours: 48)) == 1
  end

  test "hard disk watermark pauses Governor dispatch and recovers with hysteresis, and Scheduler skips hard-pressure nodes", %{
    tmp: tmp,
    ws_root: ws_root
  } do
    reg = start_supervised!({NodeRegistry, name: :"reg_wm_#{System.unique_integer([:positive])}"})
    gov = start_supervised!({Governor, name: :"gov_wm_#{System.unique_integer([:positive])}", registry: reg, slots: 2})

    {:ok, _} =
      NodeRegistry.register_node(
        %{
          node_id: "linux-main",
          transport: :local,
          os: "linux",
          arch: "x86_64",
          slots: 2,
          priority: 100,
          capabilities: ["linux"]
        },
        reg
      )

    {:ok, _} =
      NodeRegistry.register_node(
        %{
          node_id: "mac-full",
          transport: :websocket,
          os: "macos",
          arch: "arm64",
          slots: 2,
          priority: 50,
          capabilities: ["macos"],
          disk: %{"free_bytes" => 10 * 1_073_741_824, "used_percent" => 95.0}
        },
        reg
      )

    # Scheduler rejects the macOS node in hard disk pressure
    assert {:wait, reason} = Scheduler.select_node([platform: "macos"], reg)
    assert reason =~ "hard disk watermark"

    # Simulated Master disk hitting hard watermark (15 GB free, 94% used)
    disk_agent =
      start_supervised!(
        {Agent,
         fn ->
           %{
             mount: "/",
             total_bytes: 500 * 1_073_741_824,
             used_bytes: 485 * 1_073_741_824,
             free_bytes: 15 * 1_073_741_824,
             used_percent: 94.0,
             observed_at: DateTime.to_iso8601(DateTime.utc_now())
           }
         end}
      )

    hyg =
      start_supervised!(
        {DiskHygiene,
         name: :"hyg_wm_#{System.unique_integer([:positive])}",
         state_root: tmp,
         workspace_root: ws_root,
         registry: reg,
         governor: gov,
         local_node_id: "linux-main",
         auto_tick: false,
         disk_stat_fun: fn _ -> {:ok, Agent.get(disk_agent, & &1)} end}
      )

    assert {:ok, %{pressure: :hard}} = DiskHygiene.run_sweep([], hyg)
    assert Governor.snapshot(gov).disk_paused == true
    assert {:wait, pause_msg} = Governor.acquire("metalrain", "CR-1", :delivery, [platform: "linux"], gov)
    assert pause_msg =~ "hard watermark"

    # Recovery above hard watermark + hysteresis clears disk pause automatically
    Agent.update(disk_agent, fn d ->
      %{d | free_bytes: 200 * 1_073_741_824, used_bytes: 300 * 1_073_741_824, used_percent: 60.0}
    end)

    assert {:ok, %{pressure: :ok}} = DiskHygiene.run_sweep([], hyg)
    assert Governor.snapshot(gov).disk_paused == false
    assert {:ok, %{node_id: "linux-main"}} = Governor.acquire("metalrain", "CR-1", :delivery, [platform: "linux"], gov)
  end
end
