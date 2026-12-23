defmodule CrescendoMasterWeb.DashboardLive do
  @moduledoc false
  use Phoenix.LiveView

  alias CrescendoMaster.{Board, DiskHygiene, Governor, Orchestrator, QuotaProbe}
  alias CrescendoMaster.Cluster.{LeaseManager, NodeRegistry}
  alias CrescendoMaster.Routing.PolicyState
  alias CrescendoMasterWeb.Charts

  @refresh_debounce_ms 1_000
  @clock_tick_ms 15_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      if Process.whereis(CrescendoMaster.PubSub) do
        Phoenix.PubSub.subscribe(CrescendoMaster.PubSub, "crescendo:updates")
      end

      Process.send_after(self(), :clock_tick, @clock_tick_ms)
    end

    socket =
      socket
      |> assign(
        hours: 24,
        artifact_node_filter: "all",
        project_filter: "all",
        state_filter: "all",
        search: "",
        lightbox_uid: nil,
        refresh_pending: false
      )
      |> load_assigns()

    {:ok, socket}
  end

  @impl true
  def handle_info(:flush_refresh, socket) do
    {:noreply, socket |> assign(:refresh_pending, false) |> load_assigns()}
  end

  def handle_info(:clock_tick, socket) do
    Process.send_after(self(), :clock_tick, @clock_tick_ms)
    {:noreply, load_assigns(socket)}
  end

  def handle_info(_event, %{assigns: %{refresh_pending: true}} = socket) do
    {:noreply, socket}
  end

  def handle_info(_event, socket) do
    Process.send_after(self(), :flush_refresh, @refresh_debounce_ms)
    {:noreply, assign(socket, :refresh_pending, true)}
  end

  @impl true
  def handle_event("set_hours", %{"hours" => hrs}, socket) do
    hours =
      case Integer.parse(hrs) do
        {h, ""} when h in [6, 24, 48] -> h
        _ -> 24
      end

    {:noreply, socket |> assign(:hours, hours) |> load_assigns()}
  end

  def handle_event("filter_artifacts_node", %{"node" => node_id}, socket) do
    {:noreply, socket |> assign(:artifact_node_filter, node_id) |> load_assigns()}
  end

  def handle_event("filter_board", params, socket) do
    socket =
      socket
      |> assign(
        project_filter: Map.get(params, "project", socket.assigns.project_filter),
        state_filter: Map.get(params, "state", socket.assigns.state_filter),
        search: Map.get(params, "search", socket.assigns.search)
      )
      |> load_assigns()

    {:noreply, socket}
  end

  def handle_event("open_lightbox", %{"uid" => uid}, socket) do
    {:noreply, assign(socket, :lightbox_uid, uid)}
  end

  def handle_event("close_lightbox", _params, socket) do
    {:noreply, assign(socket, :lightbox_uid, nil)}
  end

  def handle_event("step_lightbox", %{"dir" => dir}, socket) do
    uids = Enum.map(socket.assigns.artifacts, & &1.uid)
    next_uid = step_uid(uids, socket.assigns.lightbox_uid, dir)
    {:noreply, assign(socket, :lightbox_uid, next_uid)}
  end

  @impl true
  def render(assigns) do
    lightbox_art = find_artifact(assigns.artifacts, assigns.lightbox_uid)
    assigns = assign(assigns, :lightbox_art, lightbox_art)

    ~H"""
    <header>
      <div>
        <h1>Crescendo v2 Coordinator</h1>
        <div class="muted">Read-Only Observability &middot; 48h Progress, Visuals &amp; Disk Hygiene &middot; Control via MCP / mTLS CLI</div>
      </div>
      <div class="header-badges">
        <span class="badge">Gain: <%= @gain.gain %></span>
        <span class={"badge " <> if(@frontier.enabled, do: "ok", else: "warn")}>
          Work Frontier: <%= if(@frontier.enabled, do: "ON", else: "OFF") %>
        </span>
        <span class="badge ok">RC &amp; Review Frontier: ON</span>
        <span class={"badge " <> pressure_class(@hygiene[:pressure])}>
          Disk: <%= disk_badge_label(@hygiene[:master_disk]) %>
        </span>
        <span class={"badge " <> service_state_class(@governor)}>
          <%= service_state_label(@governor) %>
        </span>
        <div class="pill-group" role="group" aria-label="Time window">
          <%= for h <- [6, 24, 48] do %>
            <button type="button" phx-click="set_hours" phx-value-hours={h} class={"pill-btn " <> if(@hours == h, do: "active", else: "")}>
              <%= h %>h
            </button>
          <% end %>
        </div>
      </div>
    </header>

    <%= if @hygiene[:pressure] in [:soft, :hard] or @governor[:disk_paused] do %>
      <div class={"alert-banner " <> if(@hygiene[:pressure] == :hard or @governor[:disk_paused], do: "err", else: "")}>
        <strong>
          <%= if @hygiene[:pressure] == :hard or @governor[:disk_paused], do: "HARD DISK WATERMARK — DISPATCH PAUSED:", else: "SOFT DISK WATERMARK — EMERGENCY GC ACTIVE:" %>
        </strong>
        <%= @governor[:disk_pause_reason] || "Disk usage exceeded soft watermark (#{disk_badge_label(@hygiene[:master_disk])}). Automated cleanup is reclaiming workspaces, idle Cargo slots, and expired evidence." %>
      </div>
    <% end %>

    <div class="card">
      <div class="section-head">
        <h2>
          Live Fleet Pulse
          <span class="badge accent"><%= length(@live_leases) %> active</span>
          <%= for proj <- @report_card_projects do %>
            <span class="badge warn">Report Card: <%= proj %></span>
          <% end %>
          <%= if @verifying_keys != [] do %>
            <span class="badge cyan">Verifying: <%= Enum.join(@verifying_keys, ", ") %></span>
          <% end %>
        </h2>
        <span class="tiny">Updated <%= Charts.format_relative_time(@now, @now) %> &middot; 48h ephemeral media</span>
      </div>

      <%= if @live_leases == [] do %>
        <div class="muted">No active execution leases right now.</div>
      <% else %>
        <div class="pulse-grid">
          <%= for lease <- @live_leases do %>
            <div class="pulse-card">
              <div class="pulse-top">
                <div>
                  <%= if lease.item_key do %>
                    <a href={"/work/#{lease.item_key}"}><strong><%= lease.item_key %></strong></a>
                  <% else %>
                    <strong><%= lease.lease_id %></strong>
                  <% end %>
                  <span class="badge accent"><%= lease.phase || "running" %></span>
                </div>
                <span class="tiny"><%= Charts.format_duration(lease.elapsed_sec) %></span>
              </div>
              <%= if lease.title do %>
                <div class="muted"><%= String.slice(lease.title, 0, 88) %></div>
              <% end %>
              <div class="tiny">
                Node: <strong><%= lease.node_id %></strong>
                <%= if lease.slot != nil do %> (slot <%= lease.slot %>)<% end %>
                &middot; <%= lease.provider || "-" %>/<%= lease.model || "-" %>
              </div>
              <%= if lease.latest_event do %>
                <div class="pulse-event" title={lease.latest_event}><%= lease.latest_event %></div>
              <% end %>
              <%= if lease.latest_artifact do %>
                <img
                  src={"/artifacts/#{lease.latest_artifact.uid}"}
                  alt={lease.latest_artifact.filename}
                  class="pulse-thumb"
                  loading="lazy"
                  phx-click="open_lightbox"
                  phx-value-uid={lease.latest_artifact.uid}
                />
              <% end %>
            </div>
          <% end %>
        </div>
      <% end %>

      <%= if map_size(@waiting_reasons) > 0 do %>
        <div class="waiting-strip">
          <span class="tiny"><strong>Waiting:</strong></span>
          <%= for {key, reason} <- Enum.take(@waiting_reasons, 6) do %>
            <span class="badge warn" title={to_string(reason)}><%= key %>: <%= String.slice(to_string(reason), 0, 56) %></span>
          <% end %>
        </div>
      <% end %>
    </div>

    <div class="card">
      <div class="section-head">
        <h2>
          Recent Node Visuals (48h)
          <span class="badge"><%= length(@artifacts) %> shown</span>
        </h2>
        <div class="pill-group">
          <button
            type="button"
            phx-click="filter_artifacts_node"
            phx-value-node="all"
            class={"pill-btn " <> if(@artifact_node_filter == "all", do: "active", else: "")}
          >All Nodes</button>
          <%= for nid <- @artifact_nodes do %>
            <button
              type="button"
              phx-click="filter_artifacts_node"
              phx-value-node={nid}
              class={"pill-btn " <> if(@artifact_node_filter == nid, do: "active", else: "")}
            ><%= nid %></button>
          <% end %>
        </div>
      </div>

      <%= if @artifacts == [] do %>
        <div class="muted">No image artifacts captured in the last <%= @hours %>h. Screenshots and renders generated by worker runs or Report Card probes appear here automatically.</div>
      <% else %>
        <div class="artifact-grid">
          <%= for art <- @artifacts do %>
            <div class="artifact-card" phx-click="open_lightbox" phx-value-uid={art.uid}>
              <div class="artifact-thumb-wrap">
                <img src={"/artifacts/#{art.uid}"} alt={art.filename} loading="lazy" />
              </div>
              <div class="artifact-meta">
                <div class="artifact-title" title={art.rel_path}><%= art.filename %></div>
                <div class="artifact-tags">
                  <span class="badge"><%= art.node_id %></span>
                  <%= cond do %>
                    <% art.work_item != nil -> %>
                      <span class="badge accent"><%= art.work_item.key %></span>
                    <% art.cycle != nil -> %>
                      <span class="badge warn">Cycle #<%= art.cycle.cycle_number %></span>
                    <% true -> %>
                      <span class="badge"><%= art.source_kind %></span>
                  <% end %>
                </div>
                <div class="tiny">
                  <%= Charts.format_relative_time(art.captured_at, @now) %> &middot; <%= Charts.format_bytes(art.byte_size) %>
                </div>
              </div>
            </div>
          <% end %>
        </div>
      <% end %>
    </div>

    <%= if @progress.active_cycles != [] do %>
      <div class="card">
        <h2>Active Cycle Progress</h2>
        <%= for ac <- @progress.active_cycles do %>
          <div style="margin-bottom: 10px;">
            <div class="section-head" style="margin-bottom: 4px;">
              <div>
                <strong><%= ac.project_id %> &middot; Cycle #<%= ac.cycle_number %></strong>
                <span class={"badge " <> cycle_class(ac.state)}><%= ac.state %></span>
              </div>
              <div class="muted">
                <strong><%= ac.progress_pct %>%</strong> terminal
                (<%= ac.done %> done, <%= ac.verifying %> verifying, <%= ac.in_progress %> active, <%= ac.ready %> ready, <%= ac.retired %> retired)
                <%= if ac.deadline_remaining_sec != nil do %>
                  &middot; Deadline in <strong><%= Charts.format_duration(ac.deadline_remaining_sec) %></strong>
                <% end %>
              </div>
            </div>
            <div class="cycle-bar">
              <%= if ac.total > 0 do %>
                <span class="cycle-seg done" style={"width: #{ac.done * 100 / ac.total}%"}></span>
                <span class="cycle-seg verifying" style={"width: #{ac.verifying * 100 / ac.total}%"}></span>
                <span class="cycle-seg in_progress" style={"width: #{ac.in_progress * 100 / ac.total}%"}></span>
                <span class="cycle-seg ready" style={"width: #{ac.ready * 100 / ac.total}%"}></span>
                <span class="cycle-seg retired" style={"width: #{ac.retired * 100 / ac.total}%"}></span>
              <% end %>
            </div>
          </div>
        <% end %>
      </div>
    <% end %>

    <section class="grid-3">
      <div class="card">
        <h3>
          Throughput Over Time (<%= @hours %>h)
          <span class="badge ok"><%= @progress.totals.done %> landed</span>
        </h3>
        <% tg = @throughput_svg %>
        <svg viewBox={"0 0 #{tg.width} #{tg.height}"} class="chart-svg" role="img" aria-label="Hourly throughput">
          <line x1={tg.pad_l} y1={tg.baseline_y} x2={tg.width - 28} y2={tg.baseline_y} stroke="#30363d" stroke-width="1" />
          <%= for b <- tg.bars do %>
            <%= if b.done_h > 0 do %>
              <rect x={b.x} y={b.done_y} width={b.bar_w} height={b.done_h} fill="#3fb950" rx="1">
                <title><%= b.label %> UTC: <%= b.done %> done, <%= b.retired %> retired, <%= b.runs %> runs</title>
              </rect>
            <% end %>
            <%= if b.ret_h > 0 do %>
              <rect x={b.x} y={b.ret_y} width={b.bar_w} height={b.ret_h} fill="#f85149" rx="1">
                <title><%= b.label %> UTC: <%= b.retired %> retired</title>
              </rect>
            <% end %>
          <% end %>
          <%= if tg.cum_points != "" do %>
            <polyline fill="none" stroke="#58a6ff" stroke-width="2" points={tg.cum_points} />
          <% end %>
          <%= for t <- tg.ticks do %>
            <text x={t.x} y={tg.height - 6} fill="#8b949e" font-size="10" text-anchor="middle"><%= t.label %></text>
          <% end %>
          <text x="4" y={tg.pad_t + 8} fill="#8b949e" font-size="10"><%= tg.max_bar %></text>
          <text x={tg.width - 4} y={tg.pad_t + 8} fill="#58a6ff" font-size="10" text-anchor="end"><%= tg.max_cum %></text>
        </svg>
        <div class="chart-legend">
          <span><span class="legend-dot" style="background:#3fb950;"></span>Done (<%= @progress.totals.done %>)</span>
          <span><span class="legend-dot" style="background:#f85149;"></span>Retired (<%= @progress.totals.retired %>)</span>
          <span><span class="legend-dot" style="background:#58a6ff;"></span>Cumulative Done</span>
          <span>Runs: <%= @progress.totals.runs %> ($<%= :io_lib.format("~.2f", [@progress.totals.cost_usd]) %>)</span>
        </div>
      </div>

      <div class="card">
        <h3>
          Slot Utilization (<%= @hours %>h)
          <span class="badge accent"><%= @governor[:used_slots] || 0 %> / <%= @governor[:slots] || 0 %></span>
        </h3>
        <% ug = @util_svg %>
        <%= if ug.has_data do %>
          <svg viewBox={"0 0 #{ug.width} #{ug.height}"} class="chart-svg" role="img" aria-label="Slot utilization">
            <line x1={ug.pad_l} y1={ug.baseline_y} x2={ug.width - 14} y2={ug.baseline_y} stroke="#30363d" stroke-width="1" />
            <polygon points={ug.active_area} fill="rgba(88, 166, 255, 0.22)" />
            <polyline fill="none" stroke="#8b949e" stroke-width="1.5" stroke-dasharray="4,3" points={ug.slots_line} />
            <polyline fill="none" stroke="#58a6ff" stroke-width="2" points={ug.active_line} />
            <text x="4" y={ug.pad_t + 8} fill="#8b949e" font-size="10"><%= ug.max_slots %></text>
            <text x="4" y={ug.baseline_y} fill="#8b949e" font-size="10">0</text>
          </svg>
        <% else %>
          <div class="muted" style="padding: 36px 0; text-align: center;">Collecting 5-minute utilization samples...</div>
        <% end %>
        <div class="chart-legend">
          <span><span class="legend-dot" style="background:#58a6ff;"></span>Active Leases</span>
          <span><span class="legend-dot" style="background:#8b949e;"></span>Online Capacity</span>
        </div>
      </div>

      <div class="card">
        <h3>
          Disk &amp; Quota Trends (<%= @hours %>h)
          <span class={"badge " <> pressure_class(@hygiene[:pressure])}><%= @hygiene[:pressure] || :ok %></span>
        </h3>
        <% dg = @disk_svg %>
        <%= if dg.has_data do %>
          <svg viewBox={"0 0 #{dg.width} #{dg.height}"} class="chart-svg" role="img" aria-label="Disk and quota trends">
            <line x1={dg.pad_l} y1={dg.baseline_y} x2={dg.width - 14} y2={dg.baseline_y} stroke="#30363d" stroke-width="1" />
            <line x1={dg.pad_l} y1={dg.soft_y} x2={dg.width - 14} y2={dg.soft_y} stroke="#d29922" stroke-width="1" stroke-dasharray="4,3" />
            <line x1={dg.pad_l} y1={dg.hard_y} x2={dg.width - 14} y2={dg.hard_y} stroke="#f85149" stroke-width="1" stroke-dasharray="4,3" />
            <%= if dg.disk_line != "" do %>
              <polyline fill="none" stroke="#d29922" stroke-width="2" points={dg.disk_line} />
            <% end %>
            <%= if dg.gemini_line != "" do %>
              <polyline fill="none" stroke="#3fb950" stroke-width="2" points={dg.gemini_line} />
            <% end %>
            <%= if dg.codex_line != "" do %>
              <polyline fill="none" stroke="#bc8cff" stroke-width="1.8" points={dg.codex_line} />
            <% end %>
            <text x="4" y={dg.pad_t + 8} fill="#8b949e" font-size="10">100%</text>
            <text x="4" y={dg.baseline_y} fill="#8b949e" font-size="10">0%</text>
          </svg>
        <% else %>
          <div class="muted" style="padding: 36px 0; text-align: center;">Collecting disk &amp; quota telemetry...</div>
        <% end %>
        <div class="chart-legend">
          <span><span class="legend-dot" style="background:#d29922;"></span>Disk Used % (soft <%= round(dg.soft_pct) %>% / hard <%= round(dg.hard_pct) %>%)</span>
          <span><span class="legend-dot" style="background:#3fb950;"></span>Gemini Left %</span>
          <span><span class="legend-dot" style="background:#bc8cff;"></span>Codex Left %</span>
        </div>
      </div>
    </section>

    <%= if @pillar_matrix.rows != [] do %>
      <div class="card">
        <h2>Report Card Pillar Progression</h2>
        <div style="overflow-x: auto;">
          <table>
            <thead>
              <tr>
                <th>Pillar</th>
                <%= for c <- @pillar_matrix.cycles do %>
                  <th>#<%= c.cycle_number %></th>
                <% end %>
              </tr>
            </thead>
            <tbody>
              <%= for row <- @pillar_matrix.rows do %>
                <tr>
                  <td><strong><%= row.area %></strong></td>
                  <%= for cell <- row.cells do %>
                    <td title={"#{cell.observed} #{cell.gap}"}>
                      <span class={"pillar-dot " <> cell.status}><%= cell.status %></span>
                    </td>
                  <% end %>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      </div>
    <% end %>

    <section class="grid">
      <%= for node <- @nodes do %>
        <div class="card">
          <h3>
            <span><%= node.node_id %></span>
            <span>
              <span class={"badge " <> status_class(node.status)}><%= node.status %></span>
              <%= if Map.get(node, :disk_pressure, :ok) != :ok do %>
                <span class={"badge " <> pressure_class(node.disk_pressure)}>disk:<%= node.disk_pressure %></span>
              <% end %>
            </span>
          </h3>
          <div class="muted">OS: <strong><%= node.os %>/<%= node.arch %></strong> &middot; Priority: <%= node.priority %></div>
          <div class="muted">Slots: <%= MapSet.size(node.active_leases) %> / <%= node.slots %></div>
          <div class="muted">Capabilities: <%= Enum.join(node.capabilities, ", ") %></div>
          <%= if is_map(Map.get(node, :disk)) do %>
            <% d = node.disk %>
            <% pct = d["used_percent"] || 0.0 %>
            <div class="muted" style="margin-top: 6px;">
              Disk (<%= d["mount"] || "/" %>): <strong><%= pct %>%</strong> used &middot; <%= Charts.format_bytes(d["free_bytes"]) %> free
            </div>
            <div class={"meter " <> disk_meter_class(pct)}>
              <span style={"width: #{min(max(pct, 0), 100)}%"}></span>
            </div>
          <% end %>
        </div>
      <% end %>
      <%= if @nodes == [] do %>
        <div class="card"><h3>Cluster Fleet</h3><div class="muted">No worker nodes registered yet.</div></div>
      <% end %>
    </section>

    <div class="card">
      <div class="section-head">
        <h2>
          Disk Space Hygiene (48h TTL)
          <span class={"badge " <> pressure_class(@hygiene[:pressure])}><%= @hygiene[:pressure] || :ok %></span>
        </h2>
        <span class="tiny">
          Last sweep: <%= Charts.format_relative_time(@hygiene[:last_sweep_at], @now) %>
          &middot; Reclaimed (24h): <strong><%= Charts.format_bytes(@hygiene[:reclaimed_bytes_24h] || 0) %></strong>
          &middot; Soft &lt; <%= round(get_in(@hygiene, [:watermarks, :soft_free_gb]) || 100) %> GB / <%= round(get_in(@hygiene, [:watermarks, :soft_used_percent]) || 80) %>%
          &middot; Hard &lt; <%= round(get_in(@hygiene, [:watermarks, :hard_free_gb]) || 25) %> GB / <%= round(get_in(@hygiene, [:watermarks, :hard_used_percent]) || 92) %>%
        </span>
      </div>
      <% ds = @hygiene[:directory_sizes] || %{} %>
      <div class="dir-grid">
        <div class="dir-box"><div class="tiny">Workspaces</div><div class="val"><%= Charts.format_bytes(ds[:workspaces_bytes]) %></div></div>
        <div class="dir-box"><div class="tiny">Cargo Targets</div><div class="val"><%= Charts.format_bytes(ds[:cargo_target_bytes]) %></div></div>
        <div class="dir-box"><div class="tiny">Evidence (48h)</div><div class="val"><%= Charts.format_bytes(ds[:evidence_bytes]) %></div></div>
        <div class="dir-box"><div class="tiny">Visual Artifacts</div><div class="val"><%= Charts.format_bytes(ds[:artifacts_bytes]) %></div></div>
        <div class="dir-box"><div class="tiny">Transcripts (48h)</div><div class="val"><%= Charts.format_bytes(ds[:transcripts_bytes]) %></div></div>
      </div>
    </div>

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
      <h2>Model Cost &amp; Efficiency (<%= @hours %>h)</h2>
      <%= if @model_costs == [] do %>
        <div class="muted">No model runs recorded in the last <%= @hours %>h.</div>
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
      <form phx-change="filter_board" class="filter-bar">
        <select name="project" aria-label="Filter by project">
          <option value="all" selected={@project_filter == "all"}>All Projects</option>
          <%= for p <- @projects do %>
            <option value={p.id} selected={@project_filter == p.id}><%= p.id %></option>
          <% end %>
        </select>
        <select name="state" aria-label="Filter by state">
          <option value="all" selected={@state_filter == "all"}>All States</option>
          <%= for st <- ~w(in_progress verifying ready inbox done retired) do %>
            <option value={st} selected={@state_filter == st}><%= st %></option>
          <% end %>
        </select>
        <input type="search" name="search" value={@search} placeholder="Search key or title..." phx-debounce="250" />
      </form>
      <table>
        <thead>
          <tr><th>Key</th><th>Project</th><th>State</th><th>Platform</th><th>Score</th><th>Visuals</th><th>Title</th><th>Provider</th></tr>
        </thead>
        <tbody>
          <%= for item <- @items do %>
            <% img_count = Map.get(@artifact_counts, item.id, 0) %>
            <tr>
              <td><a href={"/work/#{item.key}"}><%= item.key %></a></td>
              <td><%= item.project_id %></td>
              <td><span class={"badge " <> work_state_class(item.state)}><%= item.state %></span></td>
              <td><%= item.platform %></td>
              <td><%= item.priority_score %></td>
              <td>
                <%= if img_count > 0 do %>
                  <a href={"/work/#{item.key}#visuals"} class="badge cyan"><%= img_count %> img</a>
                <% else %>
                  <span class="tiny">-</span>
                <% end %>
              </td>
              <td><%= item.title %></td>
              <td><%= item.author_provider || "-" %></td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>

    <%= if @lightbox_art do %>
      <div class="lightbox-backdrop" phx-click="close_lightbox">
        <div class="lightbox-dialog" phx-click-away="close_lightbox">
          <div class="lightbox-header">
            <div>
              <strong><%= @lightbox_art.filename %></strong>
              <span class="badge"><%= @lightbox_art.node_id %> (<%= @lightbox_art.node_os %>)</span>
              <%= if @lightbox_art.work_item do %>
                <a href={"/work/#{@lightbox_art.work_item.key}"} class="badge accent"><%= @lightbox_art.work_item.key %></a>
              <% end %>
            </div>
            <div class="pill-group">
              <button type="button" class="pill-btn" phx-click="step_lightbox" phx-value-dir="prev">&larr; Prev</button>
              <button type="button" class="pill-btn" phx-click="step_lightbox" phx-value-dir="next">Next &rarr;</button>
              <button type="button" class="pill-btn" phx-click="close_lightbox">Close</button>
            </div>
          </div>
          <div class="lightbox-body">
            <img src={"/artifacts/#{@lightbox_art.uid}"} alt={@lightbox_art.filename} />
          </div>
          <div class="lightbox-footer">
            <span class="muted">
              Path: <code><%= @lightbox_art.rel_path %></code> &middot; <%= Charts.format_bytes(@lightbox_art.byte_size) %>
            </span>
            <span class="muted">
              Captured <%= Charts.format_relative_time(@lightbox_art.captured_at, @now) %>
              <%= if @lightbox_art.work_item do %>
                &middot; <%= @lightbox_art.work_item.title %>
              <% end %>
            </span>
          </div>
        </div>
      </div>
    <% end %>
    """
  end

  defp load_assigns(socket) do
    now = DateTime.utc_now()
    state_root = Application.get_env(:crescendo_master, :state_root, System.tmp_dir!())
    hours = socket.assigns[:hours] || 24
    proj_filter = normalize_filter(socket.assigns[:project_filter])
    state_filter = normalize_filter(socket.assigns[:state_filter])
    search = socket.assigns[:search] || ""
    art_node = normalize_filter(socket.assigns[:artifact_node_filter])

    hygiene = safe(fn -> DiskHygiene.status() end, %{pressure: :ok, directory_sizes: %{}, watermarks: %{}})
    projects = safe(fn -> Board.list_projects() end, [])

    items =
      safe(
        fn ->
          Board.list_work_items(project_id: proj_filter, state: state_filter, search: search, limit: 50)
        end,
        []
      )

    item_ids = Enum.map(items, & &1.id)
    artifact_counts = safe(fn -> Board.artifact_counts_by_work_item_ids(item_ids) end, %{})

    all_recent_artifacts = safe(fn -> Board.list_artifacts(hours: hours, limit: 60) end, [])
    artifact_nodes = all_recent_artifacts |> Enum.map(& &1.node_id) |> Enum.uniq() |> Enum.sort()

    artifacts =
      if art_node do
        Enum.filter(all_recent_artifacts, &(&1.node_id == art_node))
      else
        all_recent_artifacts
      end
      |> Enum.take(24)

    progress = safe(fn -> Board.progress_series(hours: hours, project_id: proj_filter) end, empty_progress(hours))
    orch_status = safe(fn -> Orchestrator.status() end, %{})
    raw_leases = safe(fn -> LeaseManager.list_leases() end, [])
    live_leases = build_live_leases(raw_leases, orch_status, all_recent_artifacts, now)

    assign(socket,
      now: now,
      nodes: safe(fn -> NodeRegistry.list_nodes() end, []),
      governor: safe(fn -> Governor.snapshot() end, %{}),
      quota: safe(fn -> QuotaProbe.status() end, %{pool_states: %{}, snapshots: %{}}),
      hygiene: hygiene,
      projects: projects,
      items: items,
      artifact_counts: artifact_counts,
      artifacts: artifacts,
      artifact_nodes: artifact_nodes,
      progress: progress,
      throughput_svg: Charts.throughput_geometry(progress.hourly),
      util_svg: Charts.utilization_geometry(progress.samples),
      disk_svg: Charts.disk_and_quota_geometry(progress.samples, hygiene[:watermarks] || %{}),
      pillar_matrix: Charts.pillar_trend_matrix(progress.recent_cycles),
      live_leases: live_leases,
      report_card_projects: Map.get(orch_status, :report_card_projects, []),
      verifying_keys: Map.get(orch_status, :verifying_keys, []),
      waiting_reasons: Map.get(orch_status, :waiting_reasons, %{}),
      cycles: safe(fn -> Board.list_cycles(limit: 8) end, []),
      model_costs: safe(fn -> Board.model_cost_breakdown(hours: hours) end, []),
      gain: PolicyState.gain_status(state_root),
      frontier: PolicyState.frontier_status(state_root)
    )
  end

  defp build_live_leases(leases, orch_status, recent_artifacts, now) do
    orch_leases = Map.get(orch_status, :active_leases, %{})
    live_transcripts = Map.get(orch_status, :live_transcripts, %{})
    art_by_lease = Enum.group_by(recent_artifacts, & &1.lease_id)
    seen = MapSet.new(leases, & &1.lease_id)

    from_lm =
      Enum.map(leases, fn l ->
        meta = Map.get(orch_leases, l.lease_id) || %{}
        build_pulse_entry(l.lease_id, l.node_id, l.phase, l.started_at, meta, live_transcripts, art_by_lease, now)
      end)

    from_orch =
      orch_leases
      |> Enum.reject(fn {lid, _} -> MapSet.member?(seen, lid) end)
      |> Enum.map(fn {lid, meta} ->
        build_pulse_entry(lid, meta[:node_id], "running", meta[:started_at], meta, live_transcripts, art_by_lease, now)
      end)

    Enum.sort_by(from_lm ++ from_orch, & &1.lease_id)
  end

  defp build_pulse_entry(lease_id, node_id, phase, started_at, meta, live_transcripts, art_by_lease, now) do
    route = Map.get(meta, :route) || %{}
    item_key = Map.get(meta, :item_key)
    item = if is_binary(item_key), do: safe(fn -> Board.get_work_item(item_key) end, nil), else: nil

    elapsed_sec =
      case started_at do
        %DateTime{} -> max(DateTime.diff(now, started_at, :second), 0)
        _ -> 0
      end

    latest_ev = live_transcripts |> Map.get(lease_id, []) |> List.first() |> summarize_live_event()
    latest_art = art_by_lease |> Map.get(lease_id, []) |> List.first()

    %{
      lease_id: lease_id,
      node_id: node_id || "-",
      phase: phase,
      slot: Map.get(meta, :slot),
      item_key: item_key,
      title: item && item.title,
      provider: route[:provider] && to_string(route[:provider]),
      model: route[:model],
      elapsed_sec: elapsed_sec,
      latest_event: latest_ev,
      latest_artifact: latest_art
    }
  end

  defp summarize_live_event(nil), do: nil

  defp summarize_live_event(ev) when is_map(ev) do
    kind = ev["kind"] || ev[:kind] || "event"
    payload = ev["payload"] || ev[:payload] || %{}

    detail =
      cond do
        is_binary(payload["text"]) and payload["text"] != "" -> payload["text"]
        is_binary(payload["name"]) and payload["name"] != "" -> payload["name"]
        is_binary(payload["reason"]) and payload["reason"] != "" -> payload["reason"]
        true -> ""
      end

    String.slice("#{kind}: #{detail}", 0, 120)
  end

  defp summarize_live_event(_), do: nil

  defp empty_progress(hours) do
    %{
      window_hours: hours,
      hourly: [],
      totals: %{done: 0, retired: 0, runs: 0, ok_runs: 0, cost_usd: 0.0},
      samples: [],
      active_cycles: [],
      recent_cycles: []
    }
  end

  defp find_artifact(_list, nil), do: nil
  defp find_artifact(list, uid), do: Enum.find(list, &(&1.uid == uid))

  defp step_uid([], _curr, _dir), do: nil

  defp step_uid(uids, curr, dir) do
    case Enum.find_index(uids, &(&1 == curr)) do
      nil ->
        hd(uids)

      idx ->
        delta = if dir == "prev", do: -1, else: 1
        next_idx = Integer.mod(idx + delta, length(uids))
        Enum.at(uids, next_idx)
    end
  end

  defp normalize_filter(nil), do: nil
  defp normalize_filter("all"), do: nil
  defp normalize_filter(""), do: nil
  defp normalize_filter(v), do: v

  defp safe(fun, fallback) do
    fun.()
  catch
    _, _ -> fallback
  end

  defp status_class(:online), do: "ok"
  defp status_class(:draining), do: "warn"
  defp status_class(_), do: "err"

  defp pressure_class(:hard), do: "err"
  defp pressure_class(:soft), do: "warn"
  defp pressure_class(_), do: "ok"

  defp disk_badge_label(%{used_percent: pct, free_bytes: free}) do
    "#{pct}% · #{Charts.format_bytes(free)} free"
  end

  defp disk_badge_label(_), do: "measuring"

  defp disk_meter_class(pct) when pct >= 92, do: "err"
  defp disk_meter_class(pct) when pct >= 80, do: "warn"
  defp disk_meter_class(_), do: ""

  defp service_state_class(%{disk_paused: true}), do: "err"
  defp service_state_class(%{draining: true}), do: "warn"
  defp service_state_class(_), do: "ok"

  defp service_state_label(%{disk_paused: true}), do: "DISK PAUSED"
  defp service_state_label(%{draining: true}), do: "DRAINING"
  defp service_state_label(_), do: "ACTIVE"

  defp cycle_class("completed"), do: "ok"
  defp cycle_class("executing"), do: "ok"
  defp cycle_class("report_card"), do: "warn"
  defp cycle_class(_), do: "err"

  defp work_state_class("done"), do: "ok"
  defp work_state_class("in_progress"), do: "accent"
  defp work_state_class("verifying"), do: "cyan"
  defp work_state_class("retired"), do: "err"
  defp work_state_class(_), do: ""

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

  defp pool_label("agy:gemini"), do: "AGY Gemini (Primary)"
  defp pool_label("agy:3p"), do: "AGY 3p Claude (Spillover)"
  defp pool_label("claude"), do: "Claude Direct (Opus 5.6 Primary)"
  defp pool_label("codex"), do: "Codex Direct (Astra 6.3 Primary)"
  defp pool_label(other), do: other
end

defmodule CrescendoMasterWeb.WorkItemLive do
  @moduledoc false
  use Phoenix.LiveView

  alias CrescendoMaster.Board
  alias CrescendoMasterWeb.{Charts, Transcript}

  @refresh_debounce_ms 1_000

  @impl true
  def mount(%{"key" => key}, _session, socket) do
    if connected?(socket) and Process.whereis(CrescendoMaster.PubSub) do
      Phoenix.PubSub.subscribe(CrescendoMaster.PubSub, "crescendo:updates")
    end

    socket =
      socket
      |> assign(lightbox_uid: nil, refresh_pending: false)
      |> load_item(key)

    {:ok, socket}
  end

  @impl true
  def handle_info(:flush_refresh, socket) do
    {:noreply, socket |> assign(:refresh_pending, false) |> load_item(socket.assigns.key)}
  end

  def handle_info(_event, %{assigns: %{refresh_pending: true}} = socket), do: {:noreply, socket}

  def handle_info(_event, socket) do
    Process.send_after(self(), :flush_refresh, @refresh_debounce_ms)
    {:noreply, assign(socket, :refresh_pending, true)}
  end

  @impl true
  def handle_event("open_lightbox", %{"uid" => uid}, socket) do
    {:noreply, assign(socket, :lightbox_uid, uid)}
  end

  def handle_event("close_lightbox", _params, socket) do
    {:noreply, assign(socket, :lightbox_uid, nil)}
  end

  def handle_event("step_lightbox", %{"dir" => dir}, socket) do
    uids = Enum.map(socket.assigns.artifacts, & &1.uid)
    next_uid = step_uid(uids, socket.assigns.lightbox_uid, dir)
    {:noreply, assign(socket, :lightbox_uid, next_uid)}
  end

  @impl true
  def render(assigns) do
    lightbox_art = Enum.find(assigns.artifacts, &(&1.uid == assigns.lightbox_uid))
    assigns = assign(assigns, :lightbox_art, lightbox_art)

    ~H"""
    <header>
      <div>
        <h1><a href="/">&larr;</a> <%= @key %></h1>
        <div class="muted"><%= if @item, do: @item.title, else: "Work item not found" %></div>
      </div>
      <%= if @item do %>
        <div class="header-badges">
          <span class="badge"><%= @item.state %></span>
          <span class="badge">Platform: <%= @item.platform %></span>
          <span class="badge">Author: <%= @item.author_provider || "-" %>/<%= @item.author_model || "-" %></span>
          <%= if @item.pr_url do %>
            <a href={@item.pr_url} target="_blank" rel="noopener" class="badge accent">PR #<%= @item.pr_number %></a>
          <% end %>
        </div>
      <% end %>
    </header>

    <%= if @item do %>
      <div class="card" id="visuals">
        <h3>
          Captured Visual Artifacts (48h)
          <span class="badge cyan"><%= length(@artifacts) %> images</span>
        </h3>
        <%= if @artifacts == [] do %>
          <div class="muted">No image artifacts captured for this work item within the last 48h.</div>
        <% else %>
          <div class="artifact-grid">
            <%= for art <- @artifacts do %>
              <div class="artifact-card" phx-click="open_lightbox" phx-value-uid={art.uid}>
                <div class="artifact-thumb-wrap">
                  <img src={"/artifacts/#{art.uid}"} alt={art.filename} loading="lazy" />
                </div>
                <div class="artifact-meta">
                  <div class="artifact-title" title={art.rel_path}><%= art.filename %></div>
                  <div class="artifact-tags">
                    <span class="badge"><%= art.node_id %> (<%= art.node_os %>)</span>
                    <span class="badge accent"><%= art.source_kind %></span>
                  </div>
                  <div class="tiny">
                    <%= Charts.format_relative_time(art.captured_at, @now) %> &middot; <%= Charts.format_bytes(art.byte_size) %>
                  </div>
                </div>
              </div>
            <% end %>
          </div>
        <% end %>
      </div>

      <div class="card">
        <h3>Lifecycle Timeline</h3>
        <div class="timeline">
          <%= for step <- @timeline do %>
            <div class="timeline-row">
              <span class="tiny" style="min-width: 72px;"><%= Charts.format_relative_time(step.at, @now) %></span>
              <span class={"badge " <> step.badge_class}><%= step.kind %></span>
              <span><%= step.detail %></span>
            </div>
          <% end %>
        </div>
      </div>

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

      <div class="card">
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

      <div class="card">
        <h3>Runs &amp; Telemetry</h3>
        <table>
          <thead><tr><th>Run</th><th>Role</th><th>Node</th><th>Provider/Model</th><th>Status</th><th>Duration</th><th>Tokens</th><th>Est. USD</th></tr></thead>
          <tbody>
            <%= for run <- @item.runs do %>
              <tr>
                <td><code><%= run.run_uid %></code></td>
                <td><%= run.role %></td>
                <td><%= run.node_id %> (<%= run.node_os %>)</td>
                <td><%= run.provider %>/<%= run.model %></td>
                <td><span class="badge"><%= run.status %></span></td>
                <td class="muted"><%= Charts.format_duration(run_duration_sec(run, @now)) %></td>
                <td><%= run.input_tokens + run.output_tokens %></td>
                <td>$<%= :io_lib.format("~.4f", [run.estimated_cost_usd_micro / 1_000_000]) %></td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>

      <div class="card">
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

      <%= if @lightbox_art do %>
        <div class="lightbox-backdrop" phx-click="close_lightbox">
          <div class="lightbox-dialog" phx-click-away="close_lightbox">
            <div class="lightbox-header">
              <div>
                <strong><%= @lightbox_art.filename %></strong>
                <span class="badge"><%= @lightbox_art.node_id %> (<%= @lightbox_art.node_os %>)</span>
                <span class="badge accent"><%= @lightbox_art.source_kind %></span>
              </div>
              <div class="pill-group">
                <button type="button" class="pill-btn" phx-click="step_lightbox" phx-value-dir="prev">&larr; Prev</button>
                <button type="button" class="pill-btn" phx-click="step_lightbox" phx-value-dir="next">Next &rarr;</button>
                <button type="button" class="pill-btn" phx-click="close_lightbox">Close</button>
              </div>
            </div>
            <div class="lightbox-body">
              <img src={"/artifacts/#{@lightbox_art.uid}"} alt={@lightbox_art.filename} />
            </div>
            <div class="lightbox-footer">
              <span class="muted">Path: <code><%= @lightbox_art.rel_path %></code> &middot; <%= Charts.format_bytes(@lightbox_art.byte_size) %></span>
              <span class="muted">Captured <%= Charts.format_relative_time(@lightbox_art.captured_at, @now) %></span>
            </div>
          </div>
        </div>
      <% end %>
    <% end %>
    """
  end

  defp load_item(socket, key) do
    now = DateTime.utc_now()
    item = Board.get_work_item(key, preload: true)
    transcript = if item, do: Transcript.for_work_item(item), else: %{run_uid: nil, events: []}
    artifacts = if item, do: Board.list_artifacts(work_item_id: item.id, hours: 48, limit: 48), else: []
    timeline = if item, do: build_timeline(item), else: []
    assign(socket, item: item, key: key, now: now, transcript: transcript, artifacts: artifacts, timeline: timeline)
  end

  defp build_timeline(item) do
    created = [%{at: item.inserted_at, kind: "created", badge_class: "", detail: "Source: #{item.source} · Platform: #{item.platform}"}]

    run_steps =
      Enum.map(item.runs || [], fn r ->
        %{
          at: r.started_at,
          kind: "run:#{r.role}",
          badge_class: if(r.status == "ok", do: "ok", else: "accent"),
          detail: "#{r.node_id} (#{r.provider}/#{r.model}) -> #{r.status}"
        }
      end)

    matrix_steps =
      Enum.map(item.verification_matrices || [], fn m ->
        %{
          at: m.inserted_at,
          kind: "verify",
          badge_class: if(m.status == "passed", do: "ok", else: "warn"),
          detail: "SHA #{String.slice(m.pr_head_sha, 0, 9)} -> #{m.status}"
        }
      end)

    review_steps =
      Enum.map(item.reviews || [], fn rev ->
        %{
          at: rev.inserted_at,
          kind: "review",
          badge_class: if(rev.verdict == "approve", do: "ok", else: "warn"),
          detail: "#{rev.provider}/#{rev.model} -> #{rev.verdict}"
        }
      end)

    terminal =
      if item.state in ["done", "retired"] do
        [
          %{
            at: item.updated_at,
            kind: item.state,
            badge_class: if(item.state == "done", do: "ok", else: "err"),
            detail: item.retired_reason || "Completed"
          }
        ]
      else
        []
      end

    (created ++ run_steps ++ matrix_steps ++ review_steps ++ terminal)
    |> Enum.filter(&(&1.at != nil))
    |> Enum.sort_by(&DateTime.to_unix(&1.at, :microsecond))
  end

  defp run_duration_sec(%{started_at: %DateTime{} = s, finished_at: %DateTime{} = f}, _now),
    do: max(DateTime.diff(f, s, :second), 0)

  defp run_duration_sec(%{started_at: %DateTime{} = s}, now),
    do: max(DateTime.diff(now, s, :second), 0)

  defp run_duration_sec(_, _), do: nil

  defp step_uid([], _curr, _dir), do: nil

  defp step_uid(uids, curr, dir) do
    case Enum.find_index(uids, &(&1 == curr)) do
      nil ->
        hd(uids)

      idx ->
        delta = if dir == "prev", do: -1, else: 1
        Enum.at(uids, Integer.mod(idx + delta, length(uids)))
    end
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
