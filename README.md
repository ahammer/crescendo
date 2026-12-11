# Crescendo v2

Crescendo v2 is a multi-provider, cross-platform distributed coding-agent coordinator built as an **Elixir/OTP Umbrella** (`crescendo_core`, `crescendo_worker`, `crescendo_master`) for running unattended workstreams across **Linux, macOS, and Windows**.

## Architecture Highlights

- **Elixir Umbrella with Zero-NIF Cross-Platform Workers**:
  - `apps/crescendo_core` — Pure Elixir provider runtimes (`agy`, `claude`, `codex`), cross-platform process/workspace engines, 4-pool quota normalization, Home LAN mTLS PKI, versioned wire protocol, and MCP JSON-RPC framing/proxy.
  - `apps/crescendo_worker` — Pure Elixir (zero C/NIF dependencies) slim executor daemon for Linux, macOS, and Windows (`crescendo-worker run | mcp | ctl`).
  - `apps/crescendo_master` — Linux coordinator owning the native **SQLite (WAL + FTS5)** work item & scorecard database, weighted `Governor`, `IntelligencePolicy v2`, `ReviewPolicy`, selective 3-model `Council`, best-effort 3-OS verification `FanOut`, private mTLS control plane (`:4281`), slim GitHub PR delivery bridge, MCP server, and lean strictly read-only LiveView observability dashboard (`:4280`).
- **Master-Owned Work Tracker & Scorecarding (MCP/Chat-First)**:
  - Native SQLite work items (`CR-1`, `CR-2`, ...), DAG dependencies, two-lane intake (`ready` for operator MCP items; ranked `inbox` proposals with scorecards for autonomous research), and full cycle analytics.
  - GitHub is used strictly for Git transport and Pull Request diff review/merging — zero GitHub Issues/Labels or external issue trackers.
  - Control everything from chat via `crescendo mcp` on Linux or mTLS-proxied `crescendo-worker mcp` on macOS and Windows.
- **Multi-Provider Economics**:
  - **AGY (`$200`)** is the primary workhorse: `agy:gemini` (`gemini-4-hydrogen/carbon/neon`) handles delivery, triage, helpers, research, and scorecarding, spilling over to `agy:3p` (`claude-sonnet/opus-5-5`) when `agy:gemini` dips.
  - **Claude (`$20`) & Codex (`$20`)** are strictly reserved for **cross-provider PR reviews** (distinct model family from author, tiered single vs. dual review), **selective 3-model Council** votes, and **stuck-retry escalations** (`attempt >= 2`).
- **Home LAN mTLS & Best-Effort 3-OS Verification**:
  - Self-signed Cluster CA (`crescendo cluster ca init` / `cert master` / `bundle <node_id>`) cryptographically binds each worker's `node_id` to its client certificate `CN`.
  - Best-effort parallel Linux/macOS/Windows PR verification runs on whichever OS nodes are currently online (never blocking merges when a Mac or Windows box is sleeping).

## Linux Testing Quick Start

```bash
cd elixir
mix setup
mix format --check-formatted
mix lint
mix test
mix dialyzer
```

### Booting a Test Master on Linux

1. Copy and edit [`ops/examples/crescendo.v2.yml`](ops/examples/crescendo.v2.yml) (choose free ports if your v1 service is running on `4280`).
2. Provision your Home LAN mTLS CA and worker bundles:
   ```bash
   cd elixir
   mix run -e 'CrescendoMaster.CLI.run(["cluster", "ca", "init", "/tmp/crescendo-v2/pki"])'
   mix run -e 'CrescendoMaster.CLI.run(["cluster", "cert", "master", "/tmp/crescendo-v2/pki", "--sans", "DNS:localhost,IP:127.0.0.1,IP:<YOUR_LINUX_LAN_IP>"])'
   mix run -e 'CrescendoMaster.CLI.run(["cluster", "bundle", "/tmp/crescendo-v2/pki", "mac-studio", "wss://<YOUR_LINUX_LAN_IP>:4281/cluster/ws", "--os", "macos", "--capabilities", "macos,metal,xcode"])'
   mix run -e 'CrescendoMaster.CLI.run(["cluster", "bundle", "/tmp/crescendo-v2/pki", "win-desktop", "wss://<YOUR_LINUX_LAN_IP>:4281/cluster/ws", "--os", "windows", "--capabilities", "windows,msvc,gpu"])'
   ```
3. Run the automated live Linux smoke test (zero impact on any running v1 service):
   ```bash
   ./ops/bin/linux-smoke-test
   ```
4. Launch Master with your test config:
   ```bash
   cd elixir
   mix run --no-halt -e 'CrescendoMaster.CLI.run(["master", "/path/to/crescendo.v2.yml"])'
   ```
5. Connect `agy` / `claude` / `codex` to MCP:
   ```bash
   crescendo mcp /path/to/crescendo.v2.yml
   ```
   Or from macOS/Windows using the generated bundle:
   ```bash
   crescendo-worker run /path/to/worker.yml
   crescendo-worker mcp /path/to/worker.yml
   ```

On the observability port (`4280` by default), `GET /api/v1/fleet` returns a read-only JSON
snapshot with `nodes`, `active_leases`, and `waiting_reasons`. Other methods return
`405 Method Not Allowed` with the `Allow: GET` header.

## License

[Apache License 2.0](LICENSE). See [NOTICE](NOTICE).
