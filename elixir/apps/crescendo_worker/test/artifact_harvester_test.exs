defmodule CrescendoWorker.ArtifactHarvesterTest do
  use ExUnit.Case, async: true

  alias CrescendoWorker.{ArtifactHarvester, Executor}

  @png_bytes <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0::640>>

  setup do
    tmp = Path.join(System.tmp_dir!(), "crescendo_harvester_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, tmp: tmp}
  end

  test "scan_new_images/4 discovers newly created images, skips target/.git and old repo assets, and deduplicates", %{tmp: tmp} do
    now = System.os_time(:second)
    old_img = Path.join(tmp, "repo_icon.png")
    File.write!(old_img, @png_bytes)
    File.touch!(old_img, now - 3_600)

    target_dir = Path.join(tmp, "target")
    File.mkdir_p!(target_dir)
    File.write!(Path.join(target_dir, "ignored.png"), @png_bytes)

    renders_dir = Path.join(tmp, "renders")
    File.mkdir_p!(renders_dir)
    fresh_img = Path.join(renders_dir, "frame_01.png")
    File.write!(fresh_img, @png_bytes)
    File.write!(Path.join(renders_dir, "corrupt.png"), "not-a-png-at-all")

    {entries1, seen1} = ArtifactHarvester.scan_new_images([tmp], now, %{})
    assert [%{filename: "frame_01.png", rel_path: "renders/frame_01.png", content_type: "image/png"}] = entries1

    # Second scan without modification yields nothing (deduplicated)
    {entries2, _seen2} = ArtifactHarvester.scan_new_images([tmp], now, seen1)
    assert entries2 == []
  end

  test "Executor runs live + completion harvest, exports CARGO_INCREMENTAL=0, and cleans ephemeral_workspace", %{tmp: tmp} do
    ws_root = Path.join(tmp, "workspaces")
    File.mkdir_p!(ws_root)
    parent = self()

    on_artifact = fn entry ->
      send(parent, {:harvested, entry.filename, entry.content_type})
    end

    emit = fn _type, _payload -> :ok end

    b64_png = Base.encode64(@png_bytes)

    cmd =
      "echo CARGO_INCREMENTAL=$CARGO_INCREMENTAL && " <>
        "python3 -c \"import base64, os; open('preview.png', 'wb').write(base64.b64decode('#{b64_png}')); " <>
        "open(os.path.join(os.environ['CRESCENDO_ARTIFACT_DIR'], 'hud.png'), 'wb').write(base64.b64decode('#{b64_png}'))\""

    task = %{
      "lease_id" => "lease_ephemeral_1",
      "kind" => "command",
      "work_item" => "CR-77",
      "workspace_key" => "CR-77_verify_linux",
      "ephemeral_workspace" => true,
      "command" => cmd
    }

    assert {:ok, %{"status" => "ok", "text" => out}} =
             Executor.run_task(task, ws_root, emit, on_artifact: on_artifact, artifact_poll_ms: 50)

    assert out =~ "CARGO_INCREMENTAL=0"
    assert_receive {:harvested, "preview.png", "image/png"}, 1_000
    assert_receive {:harvested, "hud.png", "image/png"}, 1_000

    # Ephemeral verification workspace was removed in after block
    refute File.exists?(Path.join(ws_root, "CR-77_verify_linux"))
  end
end
