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
  Strictly read-only JSON observability API (`GET /api/v1/state`, `GET /api/v1/work/:key`, `GET /api/v1/work/:key/transcript`).
  """
  use Phoenix.Controller, formats: [:json]

  alias CrescendoMaster.{Board, Governor, QuotaProbe}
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
      summary: safe_call(fn -> Board.cycle_summary(hours: 24) end, %{}),
      work_items: safe_call(fn -> Enum.map(Board.list_work_items(limit: 50), &serialize_item/1) end, [])
    }

    json(conn, payload)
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
      capabilities: n.capabilities
    }
  end

  defp serialize_item(i) do
    %{
      key: i.key,
      project_id: i.project_id,
      state: i.state,
      title: i.title,
      platform: i.platform,
      priority_score: i.priority_score,
      author_provider: i.author_provider,
      pr_url: i.pr_url
    }
  end
end
