defmodule CrescendoMaster.Governor do
  @moduledoc """
  Single owner of cluster-wide weighted project slot fairness (`Scheduling`),
  global drain flag, per-node Quiet Window configs, and coordination with `NodeRegistry`
  and `QuotaProbe`.
  """

  use GenServer

  alias CrescendoMaster.Cluster.{NodeRegistry, Scheduler}
  alias CrescendoMaster.{QuietWindow, Scheduling}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Reports a project's waiting demand."
  @spec report_demand(String.t(), non_neg_integer(), GenServer.server()) :: :ok
  def report_demand(project_id, demand, server \\ __MODULE__) do
    GenServer.cast(server, {:demand, project_id, demand})
  end

  @doc "Atomically acquires a weighted project slot AND selects an eligible target OS node."
  @spec acquire(String.t(), String.t(), atom(), keyword(), GenServer.server()) ::
          {:ok, NodeRegistry.node_info()} | {:wait, String.t()}
  def acquire(project_id, item_key, class, node_requirements \\ [], server \\ __MODULE__) do
    GenServer.call(server, {:acquire, project_id, item_key, class, node_requirements})
  end

  @doc "Releases a project's slot for `item_key`."
  @spec release(String.t(), String.t(), GenServer.server()) :: :ok
  def release(project_id, item_key, server \\ __MODULE__) do
    GenServer.cast(server, {:release, project_id, item_key})
  end

  @doc "Sets or clears the global dispatch drain flag."
  @spec set_drain(boolean(), String.t() | nil, GenServer.server()) :: :ok
  def set_drain(draining?, reason \\ nil, server \\ __MODULE__) do
    GenServer.call(server, {:set_drain, draining?, reason})
  end

  @doc "Sets or clears the automatic disk-watermark dispatch pause (independent of manual drain)."
  @spec set_disk_pause(boolean(), String.t() | nil, GenServer.server()) :: :ok
  def set_disk_pause(paused?, reason \\ nil, server \\ __MODULE__) do
    GenServer.call(server, {:set_disk_pause, paused?, reason})
  end

  @doc "Returns a read-only snapshot of slots, projects, drain state, and per-node quiet windows."
  @spec snapshot(GenServer.server()) :: map()
  def snapshot(server \\ __MODULE__), do: GenServer.call(server, :snapshot)

  @impl true
  def init(opts) do
    projects = Keyword.get(opts, :projects, [])
    registry = Keyword.get(opts, :registry, NodeRegistry)
    quiet_windows = Keyword.get(opts, :quiet_windows, %{})

    proj_tuples =
      Enum.map(projects, fn p ->
        {p.id, p.weight || 1, p.cap, p.research_exclusive || "project"}
      end)

    slots = Keyword.get(opts, :slots, 6)

    {:ok,
     %{
       registry: registry,
       quiet_windows: quiet_windows,
       schedule: Scheduling.new(slots, proj_tuples),
       draining: false,
       drain_reason: nil,
       disk_paused: false,
       disk_pause_reason: nil
     }}
  end

  @impl true
  def handle_call({:acquire, project_id, item_key, class, node_reqs}, _from, state) do
    cond do
      state.draining ->
        {:reply, {:wait, state.drain_reason || "service is draining"}, state}

      state.disk_paused ->
        {:reply, {:wait, state.disk_pause_reason || "service paused: hard disk watermark"}, state}

      true ->
        nodes = NodeRegistry.list_nodes(state.registry)
        total_online_slots = nodes |> Enum.filter(&(&1.status == :online)) |> Enum.map(& &1.slots) |> Enum.sum() |> max(1)

        schedule =
          state.schedule
          |> Scheduling.set_slots(total_online_slots)
          |> Scheduling.ensure_project(project_id, 1, nil, "project")

        reqs_with_qw = Keyword.put_new(node_reqs, :quiet_windows, state.quiet_windows)

        with {:ok, node} <- Scheduler.select_from_nodes(nodes, reqs_with_qw),
             {:ok, next_sched} <- Scheduling.acquire(schedule, project_id, item_key, class, System.monotonic_time(:millisecond)) do
          {:reply, {:ok, node}, %{state | schedule: next_sched}}
        else
          {:wait, reason, next_sched} ->
            {:reply, {:wait, reason}, %{state | schedule: next_sched}}

          {:wait, reason} ->
            {:reply, {:wait, reason}, %{state | schedule: schedule}}
        end
    end
  end

  def handle_call({:set_drain, draining?, reason}, _from, state) do
    {:reply, :ok, %{state | draining: draining?, drain_reason: if(draining?, do: reason || "operator drain", else: nil)}}
  end

  def handle_call({:set_disk_pause, paused?, reason}, _from, state) do
    {:reply, :ok, %{state | disk_paused: paused?, disk_pause_reason: if(paused?, do: reason || "hard disk watermark reached", else: nil)}}
  end

  def handle_call(:snapshot, _from, state) do
    now = DateTime.utc_now()

    qw_status =
      Map.new(state.quiet_windows, fn {node_id, cfg} ->
        {node_id, QuietWindow.observe(cfg, now)}
      end)

    {:reply,
     %{
       slots: state.schedule.slots,
       used_slots: Scheduling.used(state.schedule),
       draining: state.draining,
       drain_reason: state.drain_reason,
       disk_paused: state.disk_paused,
       disk_pause_reason: state.disk_pause_reason,
       quiet_windows: qw_status,
       projects:
         Map.new(state.schedule.projects, fn {id, p} ->
           {id, %{weight: p.weight, cap: p.cap, held: map_size(p.held), demand: p.demand}}
         end)
     }, state}
  end

  @impl true
  def handle_cast({:demand, project_id, demand}, state) do
    {:noreply, %{state | schedule: Scheduling.report_demand(state.schedule, project_id, demand)}}
  end

  def handle_cast({:release, project_id, item_key}, state) do
    {:noreply, %{state | schedule: Scheduling.release(state.schedule, project_id, item_key)}}
  end
end
