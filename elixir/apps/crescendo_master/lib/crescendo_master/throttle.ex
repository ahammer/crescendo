defmodule CrescendoMaster.Throttle do
  @moduledoc """
  4-pool quota evaluation (`agy:gemini`, `agy:3p`, `claude`, `codex`) and daily USD budget admission.

  Each pool evaluates to:
  - `:ok` — healthy and within limits
  - `:soft_limit` — triggers spillover from primary (`agy:gemini`) to `agy:3p`
  - `:paused` — pool is nearly exhausted or over its daily cap and pauses until reset
  """

  alias CrescendoCore.Quota.PoolSnapshot

  @type pool_status :: :ok | :soft_limit | :paused

  @default_pool_rules %{
    "agy:gemini" => %{soft_spillover_below_percent: 15.0, pause_below_percent: 3.0},
    "agy:3p" => %{soft_spillover_below_percent: 10.0, pause_below_percent: 3.0},
    "claude" => %{soft_spillover_below_percent: 15.0, pause_below_percent: 5.0, daily_budget_usd: 15.0},
    "codex" => %{soft_spillover_below_percent: 15.0, pause_below_percent: 5.0}
  }

  @doc "Evaluates all 4 pools against the latest snapshots, spend map (`%{pool_id => micro_usd}`), and rate-limit cooldowns."
  @spec evaluate(map(), map(), map(), keyword()) :: %{
          pool_states: %{optional(String.t()) => pool_status()},
          reasons: %{optional(String.t()) => String.t()},
          now: DateTime.t()
        }
  def evaluate(snapshots, spend_micro_by_pool \\ %{}, cooldowns \\ %{}, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    stale_ms = Keyword.get(opts, :quota_stale_ms, 7_200_000)
    rules = Map.merge(@default_pool_rules, Keyword.get(opts, :pool_rules, %{}))

    {states, reasons} =
      Enum.reduce(Map.keys(rules), {%{}, %{}}, fn pool_id, {st_acc, r_acc} ->
        rule = Map.fetch!(rules, pool_id)
        snap = Map.get(snapshots, pool_id)
        spent = Map.get(spend_micro_by_pool, pool_id, 0)
        cooldown_until = Map.get(cooldowns, pool_id)

        {status, reason} = evaluate_pool(rule, snap, spent, cooldown_until, now, stale_ms)
        next_reasons = if reason, do: Map.put(r_acc, pool_id, reason), else: r_acc
        {Map.put(st_acc, pool_id, status), next_reasons}
      end)

    %{pool_states: states, reasons: reasons, now: now}
  end

  defp evaluate_pool(rule, snap, spent_micro, cooldown_until, now, stale_ms) do
    cond do
      cooldown_active?(cooldown_until, now) ->
        {:paused, "rate-limited until #{DateTime.to_iso8601(cooldown_until)}"}

      over_daily_budget?(rule, spent_micro) ->
        {:paused, "daily pool budget exhausted"}

      true ->
        evaluate_windows(rule, snap, now, stale_ms)
    end
  end

  defp evaluate_windows(_rule, nil, _now, _stale_ms), do: {:ok, nil}

  defp evaluate_windows(rule, %PoolSnapshot{} = snap, now, stale_ms) do
    pause_floor = Map.get(rule, :pause_below_percent, 3.0)
    soft_floor = Map.get(rule, :soft_spillover_below_percent, 15.0)

    window_checks =
      for window_name <- Map.keys(snap.windows) do
        {freshness, rem_pct} = PoolSnapshot.remaining(snap, window_name, now, stale_ms)
        {window_name, freshness, rem_pct}
      end

    cond do
      found = Enum.find(window_checks, fn {_w, f, rem} -> f in [:fresh, :stale] and rem < pause_floor end) ->
        {w, _f, rem} = found
        {:paused, "#{w} quota #{Float.round(rem, 1)}% remaining (< #{pause_floor}%)"}

      found = Enum.find(window_checks, fn {_w, f, rem} -> f in [:fresh, :stale] and rem < soft_floor end) ->
        {w, _f, rem} = found
        {:soft_limit, "#{w} quota #{Float.round(rem, 1)}% remaining (< #{soft_floor}%)"}

      true ->
        {:ok, nil}
    end
  end

  defp cooldown_active?(%DateTime{} = until, now), do: DateTime.compare(until, now) == :gt
  defp cooldown_active?(_, _), do: false

  defp over_daily_budget?(%{daily_budget_usd: cap}, spent_micro) when is_number(cap), do: spent_micro >= round(cap * 1_000_000)
  defp over_daily_budget?(_, _), do: false
end
