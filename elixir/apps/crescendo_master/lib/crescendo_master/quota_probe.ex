defmodule CrescendoMaster.QuotaProbe do
  @moduledoc """
  Cluster-wide quota prober running on Linux Master.
  Polls `agy usage --json` (producing `agy:gemini` + `agy:3p`) and `codex` rate limits,
  tracks `claude` daily spend and rate-limit cooldowns, and exposes current 4-pool throttle state.
  """

  use GenServer
  require Logger

  alias CrescendoCore.Quota.PoolSnapshot
  alias CrescendoCore.Runtime.Providers.{Agy, Codex}
  alias CrescendoMaster.{Board, Throttle}

  @default_interval_ms 300_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Returns the latest snapshots, pacing, and evaluated 4-pool throttle status."
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @doc "Triggers an immediate synchronous quota probe."
  @spec probe_now(GenServer.server()) :: map()
  def probe_now(server \\ __MODULE__), do: GenServer.call(server, :probe_now, 30_000)

  @doc "Records provider spend (in micro-USD) for today."
  @spec record_spend(String.t(), non_neg_integer(), GenServer.server()) :: :ok
  def record_spend(pool_id, micro_usd, server \\ __MODULE__) do
    GenServer.cast(server, {:spend, pool_id, micro_usd})
  end

  @doc "Records a rate-limit cooldown on a pool."
  @spec record_rate_limit(String.t(), pos_integer(), GenServer.server()) :: :ok
  def record_rate_limit(pool_id, retry_after_ms \\ 300_000, server \\ __MODULE__) do
    GenServer.cast(server, {:rate_limit, pool_id, retry_after_ms})
  end

  @doc "Ingests an external PoolSnapshot (e.g. reported by a worker)."
  @spec report_snapshot(PoolSnapshot.t(), GenServer.server()) :: :ok
  def report_snapshot(%PoolSnapshot{} = snap, server \\ __MODULE__) do
    GenServer.cast(server, {:snapshot, snap})
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, @default_interval_ms)
    auto_probe = Keyword.get(opts, :auto_probe, true)
    persist = Keyword.get(opts, :persist, true)

    state = %{
      interval_ms: interval,
      persist: persist,
      agy_command: Keyword.get(opts, :agy_command, "agy"),
      codex_command: Keyword.get(opts, :codex_command, "codex"),
      pool_rules: Keyword.get(opts, :pool_rules, %{}),
      disabled_pools: MapSet.new(Keyword.get(opts, :disabled_pools, [])),
      snapshots: %{},
      epochs: %{},
      spend_date: Date.utc_today(),
      spend_micro: %{},
      cooldowns: %{}
    }

    if auto_probe, do: send(self(), :probe)
    {:ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    state = roll_day(state)
    {:reply, build_status(state), state}
  end

  def handle_call(:probe_now, _from, state) do
    state = do_probe(state)
    {:reply, build_status(state), state}
  end

  @impl true
  def handle_cast({:spend, pool_id, micro}, state) do
    state = roll_day(state)
    {:noreply, update_in(state.spend_micro[pool_id], &((&1 || 0) + micro))}
  end

  def handle_cast({:rate_limit, pool_id, retry_ms}, state) do
    until = DateTime.add(DateTime.utc_now(), div(retry_ms, 1000), :second)
    {:noreply, put_in(state.cooldowns[pool_id], until)}
  end

  def handle_cast({:snapshot, %PoolSnapshot{} = snap}, state) do
    {:noreply, ingest_snapshot(state, snap)}
  end

  @impl true
  def handle_info(:probe, state) do
    state = do_probe(state)
    Process.send_after(self(), :probe, state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp do_probe(state) do
    snaps = probe_agy(state.agy_command) ++ probe_codex(state.codex_command)
    Enum.reduce(snaps, state, &ingest_snapshot(&2, &1))
  end

  defp probe_agy(cmd) do
    case Agy.probe_quota(command: cmd) do
      {:ok, list} -> list
      _ -> []
    end
  end

  defp probe_codex(cmd) do
    case Codex.probe_quota(command: cmd) do
      {:ok, list} -> list
      _ -> []
    end
  end

  defp ingest_snapshot(state, %PoolSnapshot{} = snap) do
    prev = Map.get(state.snapshots, snap.pool_id)
    prev_epoch = Map.get(state.epochs, snap.pool_id)
    next_ep = PoolSnapshot.next_epoch(prev_epoch, prev, snap)
    if state.persist, do: safe_persist(snap)

    %{
      state
      | snapshots: Map.put(state.snapshots, snap.pool_id, snap),
        epochs: if(next_ep, do: Map.put(state.epochs, snap.pool_id, next_ep), else: state.epochs)
    }
  end

  defp safe_persist(snap) do
    Board.record_quota_snapshot(snap)
  rescue
    _ -> :ok
  end

  defp roll_day(state) do
    today = Date.utc_today()
    if state.spend_date == today, do: state, else: %{state | spend_date: today, spend_micro: %{}}
  end

  defp build_status(state) do
    now = DateTime.utc_now()
    eval = Throttle.evaluate(state.snapshots, state.spend_micro, state.cooldowns, now: now, pool_rules: state.pool_rules)

    {pool_states, reasons} =
      Enum.reduce(state.disabled_pools, {eval.pool_states, eval.reasons}, fn pool_id, {states, rmap} ->
        {Map.put(states, pool_id, :paused), Map.put(rmap, pool_id, "provider disabled in config")}
      end)

    pacing =
      Map.new(state.snapshots, fn {pool_id, snap} ->
        {pool_id, PoolSnapshot.pacing(snap, Map.get(state.epochs, pool_id), now)}
      end)

    %{
      observed_at: now,
      pool_states: pool_states,
      reasons: reasons,
      snapshots: Map.new(state.snapshots, fn {k, v} -> {k, PoolSnapshot.to_map(v)} end),
      spend_micro: state.spend_micro,
      pacing: pacing
    }
  end
end
