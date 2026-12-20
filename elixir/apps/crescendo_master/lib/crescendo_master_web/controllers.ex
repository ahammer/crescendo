defmodule CrescendoMasterWeb.StaticAssetController do
  @moduledoc false
  use Phoenix.Controller, formats: []

  alias CrescendoMasterWeb.StaticAssets

  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, _params) do
    case StaticAssets.fetch(conn.request_path) do
      {:ok, ct, body} ->
        conn |> put_resp_content_type(ct) |> send_resp(200, body)

      :error ->
        send_resp(conn, 404, "not found")
    end
  end
end

defmodule CrescendoMasterWeb.ApiController do
  @moduledoc """
  Strictly read-only JSON observability API (`GET /api/v1/state`, `GET /api/v1/fleet`, `GET /api/v1/work/:key`, `GET /api/v1/work/:key/transcript`).
  """
  use Phoenix.Controller, formats: [:json]

  alias CrescendoMaster.{Board, DiskHygiene, Governor, Orchestrator, QuotaProbe}
  alias CrescendoMaster.Cluster.{LeaseManager, NodeRegistry}
  alias CrescendoMaster.Routing.PolicyState
  alias CrescendoMasterWeb.Transcript

  @spec state(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def state(conn, _params) do
    state_root = Application.get_env(:crescendo_master, :state_root, System.tmp_dir!())

    payload = %{
      version: "2.0.0",
      read_only: true,
      observed_at: DateTime.to_iso8601(DateTime.utc_now()),
      policy: %{
        gain: PolicyState.gain_status(state_root),
        frontier_mode: PolicyState.frontier_status(state_root)
      },
      fleet: safe_call(fn -> Enum.map(NodeRegistry.list_nodes(), &serialize_node/1) end, []),
      active_leases: safe_call(fn -> length(LeaseManager.list_leases()) end, 0),
      governor: safe_call(fn -> Governor.snapshot() end, %{}),
      quota: safe_call(fn -> QuotaProbe.status() end, %{pool_states: %{}, snapshots: %{}}),
      disk_hygiene: safe_call(fn -> DiskHygiene.status() end, %{}),
      recent_artifacts_count: safe_call(fn -> length(Board.list_artifacts(hours: 48, limit: 100)) end, 0),
      summary: safe_call(fn -> Board.cycle_summary(hours: 24) end, %{}),
      cycles: safe_call(fn -> Enum.map(Board.list_cycles(limit: 10), &serialize_cycle/1) end, []),
      work_items: safe_call(fn -> Enum.map(Board.list_work_items(limit: 50), &serialize_item/1) end, [])
    }

    json(conn, payload)
  end

  @doc "Lists non-expired node image artifacts (max 48h window, respecting project redaction)."
  @spec artifacts(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def artifacts(conn, params) do
    hours = parse_int_param(params["hours"], 48, 1, 48)
    limit = parse_int_param(params["limit"], 48, 1, 100)

    opts =
      [hours: hours, limit: limit, exclude_redacted: true]
      |> maybe_kw(:project_id, params["project_id"])
      |> maybe_kw(:work_item_key, params["work_item"])
      |> maybe_kw(:node_id, params["node_id"])

    list = safe_call(fn -> Board.list_artifacts(opts) end, [])

    json(conn, %{
      window_hours: hours,
      count: length(list),
      artifacts: Enum.map(list, &serialize_artifact/1)
    })
  end

  @doc "Returns 6h/24h/48h progress-over-time series, samples, active cycles, and disk hygiene status."
  @spec progress(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def progress(conn, params) do
    hours = parse_int_param(params["hours"], 24, 1, 48)
    project_id = params["project_id"]
    series = safe_call(fn -> Board.progress_series(hours: hours, project_id: project_id) end, %{})

    json(conn, %{
      window_hours: hours,
      observed_at: Map.get(series, :observed_at, DateTime.to_iso8601(DateTime.utc_now())),
      totals: Map.get(series, :totals, %{}),
      hourly: Map.get(series, :hourly, []),
      samples: Enum.map(Map.get(series, :samples, []), &serialize_sample/1),
      active_cycles: Map.get(series, :active_cycles, []),
      disk_hygiene: safe_call(fn -> DiskHygiene.status() end, %{})
    })
  end

  @spec fleet(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def fleet(conn, _params) do
    nodes = safe_call(fn -> Enum.map(NodeRegistry.list_nodes(), &serialize_node/1) end, [])
    leases = safe_call(fn -> LeaseManager.list_leases() end, [])
    orch_status = safe_call(fn -> Orchestrator.status() end, %{active_leases: %{}, waiting_reasons: %{}})
    orch_leases = Map.get(orch_status, :active_leases, %{})
    waiting_reasons = orch_status |> Map.get(:waiting_reasons, %{}) |> serialize_waiting_reasons()

    json(conn, %{
      nodes: nodes,
      active_leases: serialize_leases(leases, orch_leases),
      waiting_reasons: waiting_reasons
    })
  end

  @spec fleet_method_not_allowed(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def fleet_method_not_allowed(conn, params) do
    conn
    |> put_resp_header("allow", "GET")
    |> method_not_allowed(params)
  end

  @spec work_item(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def work_item(conn, %{"key" => key}) do
    case Board.get_work_item(key, preload: true) do
      nil ->
        conn |> put_status(404) |> json(%{error: "not_found"})

      item ->
        json(conn, %{
          key: item.key,
          project_id: item.project_id,
          state: item.state,
          title: item.title,
          platform: item.platform,
          complexity: item.complexity,
          risk: item.risk,
          priority_score: item.priority_score,
          pr_url: item.pr_url,
          author_provider: item.author_provider,
          author_model: item.author_model,
          reviews: Enum.map(item.reviews || [], &%{provider: &1.provider, model: &1.model, family: &1.family, verdict: &1.verdict}),
          matrices:
            Enum.map(item.verification_matrices || [], fn m ->
              %{
                pr_head_sha: m.pr_head_sha,
                status: m.status,
                results: Enum.map(m.results || [], &%{platform: &1.platform, status: &1.status, node_id: &1.node_id})
              }
            end)
        })
    end
  end

  @spec transcript(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def transcript(conn, %{"key" => key}) do
    case Board.get_work_item(key, preload: true) do
      nil ->
        conn |> put_status(404) |> json(%{error: "not_found"})

      item ->
        snap = Transcript.for_work_item(item)

        json(conn, %{
          key: item.key,
          run_uid: snap.run_uid,
          events: snap.events
        })
    end
  end

  @spec method_not_allowed(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def method_not_allowed(conn, _params) do
    conn
    |> put_status(405)
    |> json(%{error: "method_not_allowed", message: "Dashboard and API are strictly read-only; use MCP or mTLS ctl."})
  end

  @spec not_found(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def not_found(conn, _params) do
    conn |> put_status(404) |> json(%{error: "not_found"})
  end

  defp safe_call(fun, fallback) do
    fun.()
  catch
    _, _ -> fallback
  end

  defp serialize_node(n) do
    %{
      node_id: n.node_id,
      os: n.os,
      arch: n.arch,
      status: Atom.to_string(n.status),
      slots: n.slots,
      busy_slots: MapSet.size(n.active_leases),
      priority: n.priority,
      capabilities: n.capabilities,
      disk: Map.get(n, :disk),
      disk_pressure: Atom.to_string(Map.get(n, :disk_pressure, :ok))
    }
  end

  defp serialize_artifact(a) do
    %{
      uid: a.uid,
      url: "/artifacts/#{a.uid}",
      project_id: a.project_id,
      work_item_key: a.work_item && a.work_item.key,
      work_item_title: a.work_item && a.work_item.title,
      cycle_number: a.cycle && a.cycle.cycle_number,
      node_id: a.node_id,
      node_os: a.node_os,
      source_kind: a.source_kind,
      filename: a.filename,
      rel_path: a.rel_path,
      content_type: a.content_type,
      byte_size: a.byte_size,
      captured_at: format_datetime(a.captured_at),
      expires_at: format_datetime(a.expires_at)
    }
  end

  defp serialize_sample(s) do
    %{
      observed_at: format_datetime(s.observed_at),
      active_leases: s.active_leases,
      online_slots: s.online_slots,
      items_ready: s.items_ready,
      items_in_progress: s.items_in_progress,
      items_verifying: s.items_verifying,
      items_done_24h: s.items_done_24h,
      items_retired_24h: s.items_retired_24h,
      master_disk_free_bytes: s.master_disk_free_bytes,
      master_disk_used_percent: s.master_disk_used_percent,
      node_disks: s.node_disks,
      quota_remaining: s.quota_remaining
    }
  end

  defp parse_int_param(nil, default, _min, _max), do: default

  defp parse_int_param(val, default, min_v, max_v) when is_binary(val) do
    case Integer.parse(val) do
      {n, ""} -> n |> max(min_v) |> min(max_v)
      _ -> default
    end
  end

  defp parse_int_param(val, _default, min_v, max_v) when is_integer(val), do: val |> max(min_v) |> min(max_v)
  defp parse_int_param(_, default, _min, _max), do: default

  defp maybe_kw(opts, _k, nil), do: opts
  defp maybe_kw(opts, _k, ""), do: opts
  defp maybe_kw(opts, k, v), do: Keyword.put(opts, k, v)

  defp serialize_item(i) do
    %{
      key: i.key,
      project_id: i.project_id,
      cycle_id: i.cycle_id,
      category: i.category,
      state: i.state,
      title: i.title,
      platform: i.platform,
      priority_score: i.priority_score,
      author_provider: i.author_provider,
      pr_url: i.pr_url
    }
  end

  defp serialize_cycle(c) do
    rc = if Ecto.assoc_loaded?(c.report_card), do: c.report_card, else: nil

    %{
      id: c.id,
      project_id: c.project_id,
      cycle_number: c.cycle_number,
      state: c.state,
      target_batch_size: c.target_batch_size,
      started_at: c.started_at,
      execution_started_at: c.execution_started_at,
      deadline_at: c.deadline_at,
      closed_at: c.closed_at,
      close_reason: c.close_reason,
      metrics: c.metrics,
      report_card:
        if(rc,
          do: %{
            source_sha: rc.source_sha,
            published_sha: rc.published_sha,
            summary: rc.summary,
            ratings: rc.ratings,
            evidence_dir: rc.evidence_dir
          }
        )
    }
  end

  defp serialize_leases(leases, orch_leases) when is_list(leases) and is_map(orch_leases) do
    seen_ids = MapSet.new(leases, & &1.lease_id)

    from_manager =
      Enum.map(leases, fn l ->
        serialize_lease(l, Map.get(orch_leases, l.lease_id))
      end)

    from_orch_only =
      orch_leases
      |> Enum.reject(fn {lease_id, _meta} -> MapSet.member?(seen_ids, lease_id) end)
      |> Enum.map(fn {lease_id, meta} -> serialize_orch_only_lease(lease_id, meta) end)

    Enum.sort_by(from_manager ++ from_orch_only, & &1.lease_id)
  end

  defp serialize_leases(_, _), do: []

  defp serialize_lease(l, meta) do
    base = %{
      lease_id: l.lease_id,
      node_id: l.node_id,
      status: to_string(l.status),
      phase: l.phase,
      artifacts: List.wrap(l.artifacts),
      started_at: format_datetime(l.started_at)
    }

    enrich_lease_meta(base, meta)
  end

  defp serialize_orch_only_lease(lease_id, meta) do
    base = %{
      lease_id: to_string(lease_id),
      node_id: Map.get(meta, :node_id),
      status: "running",
      phase: "running",
      artifacts: [],
      started_at: format_datetime(Map.get(meta, :started_at))
    }

    enrich_lease_meta(base, meta)
  end

  defp enrich_lease_meta(base, meta) when is_map(meta) do
    route = Map.get(meta, :route) || %{}
    run = Map.get(meta, :run)

    Map.merge(base, %{
      item_key: Map.get(meta, :item_key),
      project_id: Map.get(meta, :project_id),
      run_uid: run && Map.get(run, :run_uid),
      provider: if(route[:provider], do: to_string(route[:provider])),
      model: route[:model]
    })
  end

  defp enrich_lease_meta(base, _), do: base

  defp serialize_waiting_reasons(reasons) when is_map(reasons) do
    Map.new(reasons, fn {key, reason} ->
      {to_string(key), format_reason(reason)}
    end)
  end

  defp serialize_waiting_reasons(_), do: %{}

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason), do: inspect(reason)

  defp format_datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp format_datetime(dt) when is_binary(dt), do: dt
  defp format_datetime(_), do: nil
end
