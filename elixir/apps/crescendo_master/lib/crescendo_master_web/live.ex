defmodule CrescendoMasterWeb.DashboardLive do
  @moduledoc false
  use Phoenix.LiveView

  alias CrescendoMaster.{Board, Governor, QuotaProbe}
  alias CrescendoMaster.Cluster.NodeRegistry
  alias CrescendoMaster.Routing.PolicyState

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) and Process.whereis(CrescendoMaster.PubSub) do
      Phoenix.PubSub.subscribe(CrescendoMaster.PubSub, "crescendo:updates")
    end

    {:ok, load_assigns(socket)}
  end

  @impl true
  def handle_info(_event, socket), do: {:noreply, load_assigns(socket)}

  @impl true
  def render(assigns) do
    ~H"""
    <header>
      <div>
        <h1>Crescendo v2 Coordinator</h1>
        <div class="muted">Read-Only Observability &middot; Control via MCP / mTLS CLI</div>
      </div>
      <div>
        <span class="badge">Gain: <%= @gain.gain %></span>
        <span class={"badge " <> if(@frontier.enabled, do: "warn", else: "")}>
          Frontier: <%= if(@frontier.enabled, do: "ON", else: "OFF") %>
        </span>
        <span class={"badge " <> if(@governor[:draining], do: "warn", else: "ok")}>
          <%= if(@governor[:draining], do: "DRAINING", else: "ACTIVE") %>
        </span>
      </div>
    </header>

    <section class="grid">
      <%= for node <- @nodes do %>
        <div class="card">
          <h3><%= node.node_id %> <span class={"badge " <> status_class(node.status)}><%= node.status %></span></h3>
          <div class="muted">OS: <strong><%= node.os %>/<%= node.arch %></strong> &middot; Priority: <%= node.priority %></div>
          <div class="muted">Slots: <%= MapSet.size(node.active_leases) %> / <%= node.slots %></div>
          <div class="muted">Capabilities: <%= Enum.join(node.capabilities, ", ") %></div>
        </div>
      <% end %>
      <%= if @nodes == [] do %>
        <div class="card"><h3>Cluster Fleet</h3><div class="muted">No worker nodes registered yet.</div></div>
      <% end %>
    </section>

    <section class="grid">
      <%= for pool_id <- ~w(agy:gemini agy:3p claude codex) do %>
        <% st = Map.get(@quota[:pool_states] || %{}, pool_id, :ok) %>
        <% snap = Map.get(@quota[:snapshots] || %{}, pool_id) %>
        <div class="card">
          <h3><%= pool_label(pool_id) %> <span class={"badge " <> pool_class(st)}><%= st %></span></h3>
          <%= if snap do %>
            <%= for {wname, w} <- snap["windows"] || %{} do %>
              <div class="muted"><%= wname %>: <%= Float.round((w["remaining_percent"] || 0.0) / 1, 1) %>% left</div>
              <div class={"meter " <> meter_class(w["remaining_percent"] || 100.0)}>
                <span style={"width: #{min(max(w["remaining_percent"] || 0, 0), 100)}%"}></span>
              </div>
            <% end %>
          <% else %>
            <div class="muted">Tracked via run telemetry / local budget</div>
          <% end %>
        </div>
      <% end %>
    </section>

    <div class="card">
      <h2>Native Work Board &amp; Inbox Scorecards</h2>
      <table>
        <thead>
          <tr><th>Key</th><th>Project</th><th>State</th><th>Platform</th><th>Score</th><th>Title</th><th>Provider</th></tr>
        </thead>
        <tbody>
          <%= for item <- @items do %>
            <tr>
              <td><a href={"/work/#{item.key}"}><%= item.key %></a></td>
              <td><%= item.project_id %></td>
              <td><span class="badge"><%= item.state %></span></td>
              <td><%= item.platform %></td>
              <td><%= item.priority_score %></td>
              <td><%= item.title %></td>
              <td><%= item.author_provider || "-" %></td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>
    """
  end

  defp load_assigns(socket) do
    state_root = Application.get_env(:crescendo_master, :state_root, System.tmp_dir!())

    assign(socket,
      nodes: safe(fn -> NodeRegistry.list_nodes() end, []),
      governor: safe(fn -> Governor.snapshot() end, %{}),
      quota: safe(fn -> QuotaProbe.status() end, %{pool_states: %{}, snapshots: %{}}),
      items: safe(fn -> Board.list_work_items(limit: 50) end, []),
      gain: PolicyState.gain_status(state_root),
      frontier: PolicyState.frontier_status(state_root)
    )
  end

  defp safe(fun, fallback) do
    fun.()
  catch
    _, _ -> fallback
  end

  defp status_class(:online), do: "ok"
  defp status_class(:draining), do: "warn"
  defp status_class(_), do: "err"

  defp pool_class(:ok), do: "ok"
  defp pool_class(:soft_limit), do: "warn"
  defp pool_class(_), do: "err"

  defp meter_class(pct) when pct < 10, do: "err"
  defp meter_class(pct) when pct < 25, do: "warn"
  defp meter_class(_), do: ""

  defp pool_label("agy:gemini"), do: "AGY Gemini ($200 Primary)"
  defp pool_label("agy:3p"), do: "AGY 3p Claude (Spillover)"
  defp pool_label("claude"), do: "Claude Direct ($20 Reserved)"
  defp pool_label("codex"), do: "Codex Direct ($20 Reserved)"
  defp pool_label(other), do: other
end

defmodule CrescendoMasterWeb.WorkItemLive do
  @moduledoc false
  use Phoenix.LiveView

  alias CrescendoMaster.Board

  @impl true
  def mount(%{"key" => key}, _session, socket) do
    item = Board.get_work_item(key, preload: true)
    {:ok, assign(socket, item: item, key: key)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <header>
      <div>
        <h1><a href="/">&larr;</a> <%= @key %></h1>
        <div class="muted"><%= if @item, do: @item.title, else: "Work item not found" %></div>
      </div>
      <%= if @item do %>
        <div>
          <span class="badge"><%= @item.state %></span>
          <span class="badge">Platform: <%= @item.platform %></span>
          <span class="badge">Author: <%= @item.author_provider || "-" %>/<%= @item.author_model || "-" %></span>
        </div>
      <% end %>
    </header>

    <%= if @item do %>
      <div class="grid">
        <div class="card">
          <h3>Cross-Platform Verification Matrix</h3>
          <%= for m <- @item.verification_matrices do %>
            <div class="muted">SHA: <code><%= String.slice(m.pr_head_sha, 0, 10) %></code> &middot; Status: <strong><%= m.status %></strong></div>
            <table>
              <thead><tr><th>OS</th><th>Node</th><th>Status</th><th>Summary</th></tr></thead>
              <tbody>
                <%= for r <- m.results do %>
                  <tr><td><%= r.platform %></td><td><%= r.node_id || "-" %></td><td><%= r.status %></td><td><%= r.summary %></td></tr>
                <% end %>
              </tbody>
            </table>
          <% end %>
        </div>

        <div class="card">
          <h3>Cross-Provider Reviews</h3>
          <table>
            <thead><tr><th>Provider</th><th>Family</th><th>Verdict</th><th>Summary</th></tr></thead>
            <tbody>
              <%= for rev <- @item.reviews do %>
                <tr><td><%= rev.provider %>/<%= rev.model %></td><td><%= rev.family %></td><td><%= rev.verdict %></td><td><%= rev.summary %></td></tr>
              <% end %>
            </tbody>
          </table>
        </div>
      </div>

      <div class="card" style="margin-bottom: 16px;">
        <h3>Multi-Model Council Ballots</h3>
        <%= for cs <- @item.council_sessions do %>
          <div class="muted">Topic: <%= cs.topic %> &middot; Quorum: <%= cs.quorum_status %> &middot; Chair: <%= cs.chair_provider %>/<%= cs.chair_model %></div>
          <table>
            <thead><tr><th>Panelist</th><th>Model</th><th>Status</th><th>Opinion</th></tr></thead>
            <tbody>
              <%= for b <- cs.ballots do %>
                <tr><td><%= b.provider %></td><td><%= b.model %></td><td><%= b.status %></td><td><code><%= Jason.encode!(b.opinion) %></code></td></tr>
              <% end %>
            </tbody>
          </table>
        <% end %>
      </div>

      <div class="card" style="margin-bottom: 16px;">
        <h3>Runs &amp; Telemetry</h3>
        <table>
          <thead><tr><th>Run</th><th>Role</th><th>Node</th><th>Provider/Model</th><th>Status</th><th>Tokens</th><th>Est. USD</th></tr></thead>
          <tbody>
            <%= for run <- @item.runs do %>
              <tr>
                <td><code><%= run.run_uid %></code></td>
                <td><%= run.role %></td>
                <td><%= run.node_id %> (<%= run.node_os %>)</td>
                <td><%= run.provider %>/<%= run.model %></td>
                <td><span class="badge"><%= run.status %></span></td>
                <td><%= run.input_tokens + run.output_tokens %></td>
                <td>$<%= :io_lib.format("~.4f", [run.estimated_cost_usd_micro / 1_000_000]) %></td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>

      <div class="card">
        <h3>Workpad</h3>
        <pre><%= @item.workpad %></pre>
      </div>
    <% end %>
    """
  end
end
