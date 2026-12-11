defmodule CrescendoCore.Quota.PoolSnapshotTest do
  use ExUnit.Case, async: true

  alias CrescendoCore.Quota.PoolSnapshot

  @agy_sample """
  {
    "status": "SUCCESS",
    "command": {
      "name": "usage",
      "data": {
        "groups": [
          {
            "name": "Gemini Models",
            "buckets": [
              {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.94, "reset_time": "2026-12-17T23:22:32Z"},
              {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.85, "reset_time": "2026-12-11T09:22:32Z"}
            ]
          },
          {
            "name": "Claude and GPT models",
            "buckets": [
              {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 1.0},
              {"id": "3p-5h", "window": "5h", "remaining_fraction": 0.9}
            ]
          }
        ]
      }
    }
  }
  """

  test "normalizes agy usage --json into agy:gemini and agy:3p pools" do
    now = ~U[2026-12-11 08:00:00Z]
    assert {:ok, snapshots} = PoolSnapshot.normalize_agy_json(@agy_sample, now)
    assert length(snapshots) == 2

    gemini = Enum.find(snapshots, &(&1.pool_id == "agy:gemini"))
    three_p = Enum.find(snapshots, &(&1.pool_id == "agy:3p"))

    assert {:fresh, 94.0} = PoolSnapshot.remaining(gemini, "weekly", now, 7_200_000)
    assert {:fresh, 85.0} = PoolSnapshot.remaining(gemini, "5h", now, 7_200_000)
    assert {:fresh, 100.0} = PoolSnapshot.remaining(three_p, "weekly", now, 7_200_000)
    assert {:fresh, 90.0} = PoolSnapshot.remaining(three_p, "5h", now, 7_200_000)

    # Roundtrip serialization
    assert {:ok, roundtripped} = gemini |> PoolSnapshot.to_map() |> PoolSnapshot.from_map()
    assert roundtripped.pool_id == "agy:gemini"
    assert roundtripped.windows["5h"].remaining_percent == 85.0
  end

  test "detects stale and reset windows and computes 90% weekly pacing" do
    observed = ~U[2026-12-11 08:00:00Z]
    {:ok, [gemini | _]} = PoolSnapshot.normalize_agy_json(@agy_sample, observed)

    stale_time = ~U[2026-12-11 11:00:00Z]
    assert {:reset, 100.0} = PoolSnapshot.remaining(gemini, "5h", stale_time, 3_600_000)
    assert {:stale, 94.0} = PoolSnapshot.remaining(gemini, "weekly", stale_time, 3_600_000)

    epoch = PoolSnapshot.next_epoch(nil, nil, gemini)
    pacing = PoolSnapshot.pacing(gemini, epoch, ~U[2026-12-11 09:00:00Z])
    assert pacing.target_percent == 90
    assert pacing.interactive_allowance_percent == 10
    assert pacing.signal in ["behind", "on_pace", "ahead"]
  end

  test "normalizes codex rate limits" do
    now = ~U[2026-12-11 08:00:00Z]

    raw = %{
      "planType" => "plus",
      "primary" => %{"usedPercent" => 25, "windowDurationMins" => 300, "resetsAt" => 1_800_000_000},
      "secondary" => %{"usedPercent" => 10, "windowDurationMins" => 10_080, "resetsAt" => 1_800_500_000}
    }

    snap = PoolSnapshot.normalize_codex(raw, now)
    assert snap.pool_id == "codex"
    assert {:fresh, 75.0} = PoolSnapshot.remaining(snap, "5h", now, 7_200_000)
    assert {:fresh, 90.0} = PoolSnapshot.remaining(snap, "weekly", now, 7_200_000)
  end
end
