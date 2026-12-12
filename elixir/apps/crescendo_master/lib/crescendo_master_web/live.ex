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
        <span class={"badge " <> if(@frontier.enabled, do: "ok", else: "warn")}>
          Work Frontier: <%= if(@frontier.enabled, do: "ON", else: "OFF") %>
        </span>
        <span class="badge ok">RC &amp; Review Frontier: ON</span>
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
      <h2>Report Card Cycles</h2>
      <%= if @cycles == [] do %>
        <div class="muted">No report card cycles recorded yet.</div>
      <% else %>
        <table>
          <thead>
            <tr><th>Cycle</th><th>Project</th><th>State</th><th>Landed / Total</th><th>Categories</th><th>Published SHA</th><th>Summary</th></tr>
          </thead>
          <tbody>
            <%= for c <- @cycles do %>
              <% m = c.metrics || %{} %>
              <% rc = if Ecto.assoc_loaded?(c.report_card), do: c.report_card, else: nil %>
              <tr>
                <td><strong>#<%= c.cycle_number %></strong></td>
                <td><%= c.project_id %></td>
                <td><span class={"badge " <> cycle_class(c.state)}><%= c.state %></span></td>
                <td><%= m["items_done"] || 0 %> / <%= m["items_total"] || c.target_batch_size %> (ret: <%= m["items_retired"] || 0 %>)</td>
                <td class="muted"><%= format_categories(m["category_counts"]) %></td>
                <td class="muted"><%= if(rc && rc.published_sha, do: String.slice(rc.published_sha, 0, 9), else: "-") %></td>
                <td><%= if(rc, do: String.slice(rc.summary || "", 0, 120), else: c.close_reason || "-") %></td>
              </tr>
            <% end %>
          </tbody>
        </table>
      <% end %>
    </div>

    <div class="card">
      <h2>Model Cost &amp; Efficiency (24h)</h2>
      <%= if @model_costs == [] do %>
        <div class="muted">No model runs recorded in the last 24h.</div>
      <% else %>
        <table>
          <thead>
            <tr>
              <th>Model</th>
              <th>Provider</th>
              <th>Runs (OK%)</th>
              <th>Deliv / Rev</th>
              <th>Landed</th>
              <th>Avg Sec</th>
              <th>Tok / Run</th>
              <th>Est. $/Run</th>
              <th>Est. $/Task</th>
              <th>Total Est. $</th>
            </tr>
          </thead>
          <tbody>
            <%= for row <- @model_costs do %>
              <tr>
                <td><strong><%= row.model %></strong></td>
                <td class="muted"><%= row.provider %></td>
                <td><%= row.runs %> (<%= row.success_rate_pct %>%)</td>
                <td class="muted"><%= row.delivery_runs %> / <%= row.review_runs %></td>
                <td><strong><%= row.tasks_landed %></strong></td>
                <td class="muted"><%= row.avg_duration_sec %>s</td>
                <td class="muted"><%= row.tokens_per_run %></td>
                <td>$<%= :io_lib.format("~.3f", [row.cost_per_run_usd]) %></td>
                <td><strong><%= if row.cost_per_landed_task_usd, do: "$#{:io_lib.format("~.3f", [row.cost_per_landed_task_usd])}", else: "-" %></strong></td>
                <td class="muted">$<%= :io_lib.format("~.2f", [row.total_cost_usd]) %></td>
              </tr>
            <% end %>
          </tbody>
        </table>
      <% end %>
    </div>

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
      cycles: safe(fn -> Board.list_cycles(limit: 8) end, []),
      model_costs: safe(fn -> Board.model_cost_breakdown(hours: 24) end, []),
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

  defp cycle_class("completed"), do: "ok"
  defp cycle_class("executing"), do: "ok"
  defp cycle_class("report_card"), do: "warn"
  defp cycle_class(_), do: "err"

  defp format_categories(map) when is_map(map) and map_size(map) > 0 do
    Enum.map_join(map, ", ", fn {k, v} -> "#{k}:#{v}" end)
  end

  defp format_categories(_), do: "-"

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
  alias CrescendoMasterWeb.Transcript

  @impl true
  def mount(%{"key" => key}, _session, socket) do
    if connected?(socket) and Process.whereis(CrescendoMaster.PubSub) do
      Phoenix.PubSub.subscribe(CrescendoMaster.PubSub, "crescendo:updates")
    end

    {:ok, load_item(socket, key)}
  end

  @impl true
  def handle_info(_event, socket), do: {:noreply, load_item(socket, socket.assigns.key)}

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

      <div class="card" style="margin-bottom: 16px;">
        <h3>
          Transcript
          <%= if @transcript.run_uid do %>
            <span class="badge"><%= @transcript.run_uid %></span>
          <% end %>
        </h3>
        <%= if @transcript.events == [] do %>
          <div class="muted">No transcript events recorded yet.</div>
        <% else %>
          <div style="max-height: 280px; overflow-y: auto;">
            <table>
              <thead><tr><th>Time</th><th>Kind</th><th>Detail</th></tr></thead>
              <tbody>
                <%= for ev <- @transcript.events do %>
                  <tr>
                    <td class="muted"><%= event_timestamp(ev) %></td>
                    <td><span class="badge"><%= event_kind(ev) %></span></td>
                    <td><code><%= event_summary(ev) %></code></td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        <% end %>
      </div>

      <div class="card">
        <h3>Workpad</h3>
        <pre><%= @item.workpad %></pre>
      </div>
    <% end %>
    """
  end

  defp load_item(socket, key) do
    item = Board.get_work_item(key, preload: true)
    transcript = if item, do: Transcript.for_work_item(item), else: %{run_uid: nil, events: []}
    assign(socket, item: item, key: key, transcript: transcript)
  end

  defp event_timestamp(%{"timestamp" => ts}) when is_binary(ts), do: ts
  defp event_timestamp(%{"ts" => ts}) when is_binary(ts), do: ts
  defp event_timestamp(_), do: "-"

  defp event_kind(%{"kind" => kind}) when is_binary(kind), do: kind
  defp event_kind(%{"type" => type}) when is_binary(type), do: type
  defp event_kind(%{"event" => ev}) when is_binary(ev), do: ev
  defp event_kind(_), do: "event"

  defp event_summary(%{"payload" => payload}) when is_map(payload), do: payload_summary(payload)
  defp event_summary(%{"text" => text}) when is_binary(text) and text != "", do: truncate(text)
  defp event_summary(%{"message" => msg}) when is_binary(msg) and msg != "", do: truncate(msg)

  defp event_summary(ev) when is_map(ev) do
    ev
    |> Map.drop(["timestamp", "ts", "kind", "type", "event"])
    |> Jason.encode!()
    |> truncate()
  end

  defp event_summary(other), do: other |> Jason.encode!() |> truncate()

  defp payload_summary(%{"text" => text}) when is_binary(text) and text != "", do: truncate(text)

  defp payload_summary(%{"name" => name, "arguments" => args}) when is_binary(name) and not is_nil(args) do
    truncate("#{name} #{Jason.encode!(args)}")
  end

  defp payload_summary(%{"name" => name}) when is_binary(name) and name != "", do: truncate(name)
  defp payload_summary(%{"reason" => reason}) when is_binary(reason) and reason != "", do: truncate(reason)
  defp payload_summary(payload), do: payload |> Jason.encode!() |> truncate()

  defp truncate(str) do
    if String.length(str) > 200 do
      String.slice(str, 0, 200) <> "..."
    else
      str
    end
  end
end
