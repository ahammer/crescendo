# Crescendo v2 Disk Space Hygiene & Auto-Cleanup Notes

## 2026-12-19 Incident Snapshot

After ~8 days of autonomous operation (17 cycles, 408 terminal MetalRain work items), the Linux host NVMe reached **94% full (816 GB used / 53 GB free)**. Of that, **676 GB (83% of the entire disk)** lived under `~/.local/state/crescendo-v2`:

| Directory | Size before cleanup | Share of state | Root cause |
| --- | ---: | ---: | --- |
| `cargo-target/metalrain/slot-{0,1,2,3}` + orphan `cargo-target/debug` | **335 GB** *(+30 GB `slot-report_card`)* | 54% | Per-slot Cargo target dirs grow unbounded across hundreds of branch/commit switches (`debug/build` + `debug/incremental` alone reached 111 GB in `slot-3` and 97 GB in `slot-0`). |
| `workspaces/` | **180 GB** | 27% | 414 standalone git clones (`metalrain_CR-*`, `crescendo_CR-*`, `CR-*_verify_linux`) left behind after terminal state; 17 also contained 1–20 GB local `target/` dirs (`CR-5` 20 GB, `CR-303` 19 GB, `CR-4` 11 GB). |
| `evidence/metalrain/` | **128 GB** *(119 GB CRs + 8.9 GB `cycles/`)* | 19% | No TTL/retention on per-CR evidence, and runs copied unstripped debug ELF binaries (`base-sandbox`/`head-sandbox` 726 MB each, `*-harness` 511 MB each, `*-tests` 148 MB each) per SHA (`CR-195` alone was 14 GB). |
| `perf-cr346/` | **4.4 GB** | <1% | One-off perf artifact left outside managed directories after `CR-346` retired. |

Reclaiming only terminal workspaces, terminal CR evidence, idle cargo slots (`slot-0..3`), `cargo-target/debug`, and `perf-cr346` freed **~636 GB** immediately (94% → 21% disk usage, 689 GB free).

---

## Why Crescendo v2 Accumulates Unbounded Disk Usage

1. **Workspace removal is implemented but never wired up.**
   - `CrescendoCore.Workspace.remove/3` exists in `elixir/apps/crescendo_core/lib/crescendo_core/workspace.ex`, but is currently only called from tests (`workspace_and_tls_test.exs`).
   - Neither `CrescendoMaster.Orchestrator` (on transition to `done` / `retired`) nor `CrescendoWorker.Executor` (after verification `command` leases like `CR-*_verify_linux`) deletes completed workspaces.
   - Because each workspace is a standalone clone (~250 MB for MetalRain) rather than a shared-object clone or git worktree, 400 CRs cost ~100 GB even without local build artifacts—and whenever a command drops `CARGO_TARGET_DIR`, a single workspace adds 10–20 GB.
   - Remote workers (`~/crescendo-workspaces`, `C:/crescendo/workspaces`) suffer the same leak.

2. **Cargo target slots accumulate dead fingerprints and incremental caches forever.**
   - `CARGO_TARGET_DIR` is pinned per slot (`slot-${CRESCENDO_SLOT}` in `~/.config/crescendo-v2/crescendo.yml`) to keep builds warm across leases.
   - Cargo never garbage-collects stale crate hashes in `debug/build/` or `debug/incremental/` across hundreds of commits/feature flags, nor cross-target subdirectories (`x86_64-pc-windows-gnu`, `aarch64-apple-darwin`, `wasm32-unknown-unknown`, `aarch64-linux-android`).
   - Four delivery slots plus `slot-report_card` multiply this bloat by 5x.

3. **Evidence directories have no retention policy and store compiled debug binaries.**
   - `ReportCardRunner.reset_evidence_dir/1` only clears the *current* cycle directory; older `cycles/cycle-*` (~580–690 MB each) accumulate linearly forever even though `report_cards.markdown` and `probe_results` are already stored in `crescendo.db`.
   - Per-CR evidence under `METALRAIN_SYMPHONY_EVIDENCE_ROOT` is never pruned after the CR closes/retires.
   - Worse, comparison/verification scripts stash full unstripped debug executables inside per-SHA evidence directories alongside logs and screenshots.

---

## Ideas to Auto-Clean and Keep Disk Free

### 1. Reclaim Workspaces on Terminal Transitions & Verification Exit (High impact, low risk)
- **Hook terminal states in `CrescendoMaster`:** When a work item transitions to `done` or `retired` (and has no active lease), enqueue `Workspace.remove/3` for `<project>_<KEY>` and any `<KEY>_verify_*` workspace—both locally and via a lightweight `"workspace.remove"` cluster message to remote workers.
- **Immediate cleanup for command-only verification workspaces:** In `CrescendoWorker.Executor`, allow `"ephemeral_workspace" => true` on verification matrix tasks so `CR-*_verify_*` directories are removed in the `after` block (or reuse a fixed per-slot verification checkout instead of creating one per CR).
- **Periodic orphan sweeper:** On cycle boundaries (and at boot), scan `workspace_root` and delete any directory whose CR key is terminal in `crescendo.db` and not referenced by `active_leases` (preserving `*_report_card`).
- **Optional optimization:** Use a local bare mirror (`git clone --reference` / `--shared` or `git worktree` per slot) so active clones don't duplicate `.git/objects` and `north-star/` assets.

### 2. Bound `cargo-target` Growth (Highest space impact)
- **Disable incremental compilation in delivery/verify slots (`CARGO_INCREMENTAL=0`):** Incremental caches accounted for **138 GB** across the 5 slots and give minimal benefit when each slot jumps between unrelated CR branches. Setting `CARGO_INCREMENTAL=0` in project `env` eliminates `debug/incremental/` growth immediately.
- **Cycle-boundary slot hygiene:** Between cycles (when delivery slots `0..N` are idle):
  - Run `cargo-sweep --time 2` or `--maxsize <GB>` (or a native Elixir/Rust age-based pruner on `debug/build/` and `release/build/`), **or**
  - Enforce a per-slot size cap (e.g., if `du(slot-k) > 25 GB` while `slot-k` is idle, atomically rename `slot-k` → `.trash-slot-k` and delete it in the background so the next lease rebuilds cleanly).
- **Shared compilation cache:** Consider `sccache` (with a hard disk size cap like `SCCACHE_CACHE_SIZE="40G"`) so slots can share compiled dependencies with bounded LRU eviction instead of 5× duplicated target trees.
- **Guard against in-workspace `target/`:** Ensure `CARGO_TARGET_DIR` is always exported to subshells/hooks and assert/warn if a workspace creates a local `target/` directory.

### 3. Prune Evidence & Stop Storing Binaries in Evidence (High impact)
- **Per-CR evidence retention:** Once a work item is `done` or `retired`, prune its evidence directory after a short grace window (e.g., 24–48 hours, or keep only the last N terminal CRs). Optionally retain only lightweight artifacts (`*.log`, `*.json`, `*.jsonl`, `*.md`, `*.html`, `*.png`) and immediately delete executables/raw dumps on terminal transition.
- **Cycle evidence retention:** Keep full `cycles/cycle-*` directories for the last `K` cycles (e.g., `K = 3`), since report card markdown and structured probe summaries are persisted in `crescendo.db`.
- **Upstream MetalRain fix:** Audit the scripts/xtasks writing into `METALRAIN_SYMPHONY_EVIDENCE_ROOT` so they never copy unstripped ELF binaries (`base-sandbox`, `head-sandbox`, `*-harness`, `*-tests`) into evidence folders (run them from `CARGO_TARGET_DIR` or a scratch temp dir and delete binaries right after capturing metrics/renders).

### 4. Disk Free Watermark Circuit-Breaker (Safety net)
- Add a lightweight periodic disk check (e.g., `df` / `:disksup` every 5 minutes in `CrescendoMaster` and workers):
  - **Soft watermark (e.g., `< 100 GB` free or `> 80%` used):** Automatically run an emergency GC pass:
    1. Remove all terminal workspaces not in `active_leases`.
    2. Delete `debug/incremental` (or whole idle slots) in `cargo-target`.
    3. Prune terminal CR evidence older than 6 hours and cycle evidence older than the last 2 cycles.
  - **Hard watermark (e.g., `< 25 GB` free or `> 92%` used):** Pause new lease dispatch, emit a high-visibility alert/event on the dashboard/MCP fleet status, and avoid crashing active builds or corrupting SQLite with `ENOSPC`.

---

## Implemented Automated Hygiene & 48h Retention (Crescendo v2)

All four layers above are now built natively into Crescendo v2 (`CrescendoMaster.DiskHygiene`, `CrescendoCore.DiskStats`, `CrescendoWorker.Executor`, `CrescendoWorker.Client`):

1. **Terminal & Ephemeral Workspace Reclamation**
   - `Orchestrator` and `ReportCardRunner` call `DiskHygiene.reclaim_work_item_workspaces/1` whenever a work item reaches `done` or `retired`, deleting `<project>_<KEY>` and `<KEY>_verify_*` locally and broadcasting `"workspace.remove"` to remote macOS/Windows workers.
   - `FanOut` marks cross-OS verification matrix tasks `"ephemeral_workspace" => true` so `Executor` removes them immediately after harvesting visual artifacts.
   - Periodic sweeps (and cycle-close hooks) remove orphaned terminal/stale (`> 48h`) workspaces locally and via `"hygiene.sweep"` frames while always preserving active lease workspaces and `*_report_card`.

2. **Bounded Cargo Targets (`CARGO_INCREMENTAL=0` + Idle Slot Size Cap)**
   - `Executor`, `Orchestrator`, and `ReportCardRunner` default `CARGO_INCREMENTAL=0` unless explicitly overridden in project `env`.
   - `DiskHygiene` deletes orphan `cargo-target/debug`, strips `debug/incremental` and `release/incremental` from idle slots, and atomically renames + deletes idle `slot-*` directories exceeding `cargo_slot_max_gb` (default `25 GB`, `10 GB` under soft pressure).

3. **48-Hour Retention Across All Filesystem Artifacts & High-Frequency Samples**
   - Harvested node image artifacts (`artifacts/` + `artifacts` table), JSONL transcripts (`transcripts/`), per-CR and cycle evidence (`evidence/`), `progress_samples`, and `quota_snapshots` are all automatically pruned at `retention_hours: 48` (shortened under soft/hard pressure).
   - Compiled ELF/Mach-O/PE executables `>= strip_evidence_binaries_mb` (default `10 MB`) inside `evidence/` are stripped immediately on every sweep without touching logs, JSON, or PNG screenshots.
   - Stored visual artifacts are additionally capped at `max_artifacts_mb: 2048` (oldest-first eviction).

4. **Per-Node Disk Telemetry & Watermark Circuit-Breaker**
   - Every worker (`HealthProbe`) reports live disk stats in `node.hello` and `node.heartbeat`; `NodeRegistry` tracks per-node `disk_pressure` (`:ok | :soft | :hard`) and `Scheduler` avoids nodes in `:hard` pressure.
   - Master `DiskHygiene` monitors `state_root` every 5 minutes: soft watermark (`< 100 GB` free or `>= 80%` used) runs an immediate aggressive sweep; hard watermark (`< 25 GB` free or `>= 92%` used) pauses dispatch in `Governor` (`disk_paused: true`, auto-clearing with 5 GB / 2% hysteresis) and shows a dashboard alert banner.

### Optional `crescendo.yml` Configuration

```yaml
hygiene:
  enabled: true
  retention_hours: 48
  check_interval_ms: 300000
  soft_free_gb: 100
  soft_used_percent: 80.0
  hard_free_gb: 25
  hard_used_percent: 92.0
  cargo_incremental: false
  cargo_slot_max_gb: 25
  max_artifacts_mb: 2048
  strip_evidence_binaries_mb: 10
```

### Operator MCP Tools
- `crescendo_disk_status` (read-only): reports Master & per-node disk stats, managed directory sizes, watermark pressure, and 24h reclaimed bytes.
- `crescendo_disk_cleanup` (operator-only): triggers an immediate sweep (`{"mode": "normal" | "aggressive" | "cycle"}`).
