defmodule CrescendoMaster.Config do
  @moduledoc """
  Loads and validates `crescendo.yml` for the Linux Master service.
  """

  @type t :: %{
          path: Path.t(),
          state_root: Path.t(),
          database_path: Path.t(),
          server: %{host: String.t(), port: non_neg_integer()},
          cluster: %{
            enabled: boolean(),
            host: String.t(),
            port: non_neg_integer(),
            pki_dir: Path.t(),
            heartbeat_interval_ms: pos_integer(),
            lease_grace_ms: pos_integer(),
            local_worker: map()
          },
          providers: map(),
          pool_rules: map(),
          routing: %{delivery_weights: map() | nil},
          quiet_windows: map(),
          hygiene: map(),
          projects: [map()]
        }

  @doc "Reads and normalizes a `crescendo.yml` file."
  @spec load(Path.t()) :: {:ok, t()} | {:error, term()}
  def load(path) when is_binary(path) do
    exp = Path.expand(path)
    base_dir = Path.dirname(exp)

    with {:ok, %{} = raw} <- YamlElixir.read_from_file(exp) do
      state_root = resolve_path(base_dir, get_in(raw, ["paths", "state"]) || "state")
      server_raw = Map.get(raw, "server", %{})
      cluster_raw = Map.get(raw, "cluster", %{})
      providers = Map.get(raw, "providers", %{})

      projects =
        raw
        |> Map.get("projects", %{})
        |> Enum.map(fn {id, cfg} -> normalize_project(id, cfg || %{}) end)
        |> Enum.sort_by(& &1.id)

      {:ok,
       %{
         path: exp,
         state_root: state_root,
         database_path: Path.join(state_root, "crescendo.db"),
         server: %{host: to_string(server_raw["host"] || "127.0.0.1"), port: server_raw["port"] || 4280},
         cluster: parse_cluster(cluster_raw, raw, base_dir, state_root),
         providers: providers,
         pool_rules: extract_pool_rules(providers),
         routing: %{delivery_weights: parse_delivery_weights(get_in(raw, ["routing", "delivery_weights"]))},
         quiet_windows: Map.get(raw, "quiet_windows", %{}),
         hygiene: parse_hygiene(Map.get(raw, "hygiene", %{})),
         projects: projects
       }}
    end
  end

  @doc "Returns normalized disk-space hygiene settings merged with safe defaults."
  @spec default_hygiene() :: map()
  def default_hygiene do
    %{
      enabled: true,
      retention_hours: 48,
      check_interval_ms: 300_000,
      soft_free_gb: 100.0,
      soft_used_percent: 80.0,
      hard_free_gb: 25.0,
      hard_used_percent: 92.0,
      cargo_incremental: false,
      cargo_slot_max_gb: 25.0,
      max_artifacts_mb: 2048,
      strip_evidence_binaries_mb: 10
    }
  end

  defp parse_hygiene(raw) when is_map(raw) do
    d = default_hygiene()

    %{
      enabled: Map.get(raw, "enabled", d.enabled) != false,
      retention_hours: parse_pos_int(raw["retention_hours"], d.retention_hours),
      check_interval_ms: parse_pos_int(raw["check_interval_ms"], d.check_interval_ms),
      soft_free_gb: parse_pos_float(raw["soft_free_gb"], d.soft_free_gb),
      soft_used_percent: parse_pos_float(raw["soft_used_percent"], d.soft_used_percent),
      hard_free_gb: parse_pos_float(raw["hard_free_gb"], d.hard_free_gb),
      hard_used_percent: parse_pos_float(raw["hard_used_percent"], d.hard_used_percent),
      cargo_incremental: Map.get(raw, "cargo_incremental", d.cargo_incremental) == true,
      cargo_slot_max_gb: parse_pos_float(raw["cargo_slot_max_gb"], d.cargo_slot_max_gb),
      max_artifacts_mb: parse_pos_int(raw["max_artifacts_mb"], d.max_artifacts_mb),
      strip_evidence_binaries_mb: parse_pos_int(raw["strip_evidence_binaries_mb"], d.strip_evidence_binaries_mb)
    }
  end

  defp parse_hygiene(_), do: default_hygiene()

  defp parse_pos_int(v, _default) when is_integer(v) and v > 0, do: v
  defp parse_pos_int(_, default), do: default

  defp parse_pos_float(v, _default) when is_number(v) and v > 0, do: v / 1
  defp parse_pos_float(_, default), do: default

  defp parse_cluster(cluster_raw, raw, base_dir, state_root) do
    %{
      enabled: Map.get(cluster_raw, "enabled", true),
      host: to_string(cluster_raw["host"] || "0.0.0.0"),
      port: cluster_raw["port"] || 4281,
      pki_dir: resolve_path(base_dir, cluster_raw["pki_dir"] || Path.join(state_root, "pki")),
      heartbeat_interval_ms: cluster_raw["heartbeat_interval_ms"] || 15_000,
      lease_grace_ms: cluster_raw["lease_grace_ms"] || 60_000,
      local_worker: parse_local_worker(Map.get(cluster_raw, "local_worker", %{}), raw, base_dir, state_root)
    }
  end

  defp parse_local_worker(local_raw, raw, base_dir, state_root) do
    %{
      enabled: Map.get(local_raw, "enabled", true),
      node_id: to_string(local_raw["node_id"] || "linux-main"),
      slots: local_raw["slots"] || get_in(raw, ["pool", "slots"]) || 3,
      priority: local_raw["priority"] || 100,
      capabilities: List.wrap(local_raw["capabilities"] || ["linux"]),
      locks: local_raw["locks"] || %{},
      workspace_root: resolve_path(base_dir, local_raw["workspace_root"] || Path.join(state_root, "workspaces"))
    }
  end

  defp normalize_project(id, cfg) do
    %{
      id: to_string(id),
      name: to_string(cfg["name"] || id),
      repo_slug: to_string(cfg["repo"] || cfg["repo_slug"] || id),
      default_branch: to_string(cfg["default_branch"] || "main"),
      weight: cfg["weight"] || 1,
      cap: cfg["cap"],
      research_exclusive: to_string(cfg["research_exclusive"] || "project"),
      autopilot_merge: cfg["autopilot_merge"] == true,
      auto_promote_min_score: (cfg["auto_promote_min_score"] || 4.0) / 1,
      redact: cfg["redact"] == true,
      enabled: Map.get(cfg, "enabled", true),
      config_json: build_project_config_json(cfg)
    }
  end

  defp build_project_config_json(cfg) do
    %{
      "hooks" => cfg["hooks"] || %{},
      "verification" => cfg["verification"] || %{},
      "autopilot" => cfg["autopilot"] || %{},
      "report_card" => cfg["report_card"] || %{},
      "delivery" => cfg["delivery"] || %{},
      "env" => cfg["env"] || %{},
      "delivery_mode" => to_string(cfg["delivery_mode"] || "github_pr"),
      "local_repo_path" => cfg["local_repo_path"]
    }
  end

  defp extract_pool_rules(providers) when is_map(providers) do
    agy_pools = get_in(providers, ["agy", "pools"]) || %{}
    claude_cfg = Map.get(providers, "claude", %{})
    codex_pools = get_in(providers, ["codex", "pools"]) || %{}

    %{}
    |> maybe_put_rule("agy:gemini", agy_pools["gemini"])
    |> maybe_put_rule("agy:3p", agy_pools["3p"])
    |> maybe_put_rule("claude", claude_cfg)
    |> maybe_put_rule("codex", codex_pools["default"])
  end

  defp maybe_put_rule(acc, _pool_id, nil), do: acc

  defp maybe_put_rule(acc, pool_id, %{} = cfg) do
    rule =
      %{}
      |> maybe_put(:soft_spillover_below_percent, cfg["soft_spillover_below_percent"])
      |> maybe_put(:pause_below_percent, cfg["pause_below_percent"])
      |> maybe_put(:daily_budget_usd, cfg["daily_budget_usd"])

    if map_size(rule) == 0, do: acc, else: Map.put(acc, pool_id, rule)
  end

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v / 1)

  defp parse_delivery_weights(weights) when is_map(weights) and map_size(weights) > 0 do
    parsed =
      Enum.reduce(weights, %{}, fn {k, v}, acc ->
        if is_integer(v) and v >= 0, do: Map.put(acc, to_string(k), v), else: acc
      end)

    if map_size(parsed) > 0, do: parsed, else: nil
  end

  defp parse_delivery_weights(_), do: nil

  defp resolve_path(base_dir, path) when is_binary(path) do
    expanded = Path.expand(path)
    if String.starts_with?(path, "/") or String.starts_with?(path, "~"), do: expanded, else: Path.expand(path, base_dir)
  end
end
