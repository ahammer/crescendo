defmodule CrescendoCore.Quota.PoolSnapshot do
  @moduledoc """
  Normalized account quota snapshot for a single provider pool
  (`"agy:gemini"`, `"agy:3p"`, `"claude"`, `"codex"`).
  """

  @type window :: %{
          name: String.t(),
          used_percent: float(),
          remaining_percent: float(),
          window_minutes: pos_integer() | nil,
          resets_at: integer() | nil
        }

  @type t :: %__MODULE__{
          pool_id: String.t(),
          provider: atom(),
          plan: String.t() | nil,
          observed_at: DateTime.t(),
          windows: %{optional(String.t()) => window()}
        }

  @type freshness :: :fresh | :stale | :reset | :unknown

  @enforce_keys [:pool_id, :provider, :observed_at, :windows]
  defstruct [:pool_id, :provider, :plan, :observed_at, windows: %{}]

  @doc "Parses the JSON output of `agy usage --json` into per-group pool snapshots (`agy:gemini` and `agy:3p`)."
  @spec normalize_agy_json(String.t() | map(), DateTime.t()) :: {:ok, [t()]} | {:error, term()}
  def normalize_agy_json(raw, observed_at \\ DateTime.utc_now())

  def normalize_agy_json(raw, %DateTime{} = observed_at) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, decoded} -> normalize_agy_json(decoded, observed_at)
      {:error, reason} -> {:error, {:invalid_json, reason}}
    end
  end

  def normalize_agy_json(%{"command" => %{"data" => %{"groups" => groups}}}, %DateTime{} = observed_at) when is_list(groups) do
    snapshots =
      groups
      |> Enum.map(&agy_group_to_snapshot(&1, observed_at))
      |> Enum.reject(&is_nil/1)

    {:ok, snapshots}
  end

  def normalize_agy_json(_, _observed_at), do: {:error, :unexpected_agy_usage_payload}

  @doc "Normalizes a Codex `account/rateLimits/read` rateLimits map into a `" <> "`codex`" <> "` PoolSnapshot."
  @spec normalize_codex(map(), DateTime.t()) :: t() | nil
  def normalize_codex(raw, %DateTime{} = observed_at \\ DateTime.utc_now()) when is_map(raw) do
    windows =
      for key <- ["primary", "secondary"],
          %{} = w <- [fetch_field(raw, key)],
          norm = codex_window(key, w),
          norm != nil,
          into: %{},
          do: {norm.name, norm}

    if map_size(windows) == 0 do
      nil
    else
      %__MODULE__{
        pool_id: "codex",
        provider: :codex,
        plan: fetch_field(raw, "planType") || fetch_field(raw, "plan_type"),
        observed_at: observed_at,
        windows: windows
      }
    end
  end

  @doc "Returns `{freshness, remaining_percent}` for a named window (`\"5h\"`, `\"weekly\"`, `\"daily\"`)."
  @spec remaining(t() | nil, String.t(), DateTime.t(), non_neg_integer()) :: {freshness(), float() | nil}
  def remaining(%__MODULE__{windows: windows} = snapshot, window_name, %DateTime{} = now, stale_after_ms) do
    case Map.get(windows, window_name) do
      nil -> {:unknown, nil}
      window -> window_state(snapshot, window, now, stale_after_ms)
    end
  end

  def remaining(_, _window_name, _now, _stale_after_ms), do: {:unknown, nil}

  @doc "Computes a soft 90% weekly pacing signal leaving a 10% interactive reserve."
  @spec pacing(t() | nil, map() | nil, DateTime.t()) :: map()
  def pacing(
        %__MODULE__{windows: %{"weekly" => %{resets_at: deadline, used_percent: used}}} = quota,
        %{started_at: %DateTime{} = start, initial_used_percent: initial} = epoch,
        %DateTime{} = now
      )
      when is_integer(deadline) do
    {freshness, _rem} = remaining(quota, "weekly", now, 7_200_000)
    horizon = max(deadline - DateTime.to_unix(start), 1)
    elapsed = min(max(DateTime.diff(now, start, :second), 0), horizon)
    target = initial + max(90.0 - initial, 0.0) * elapsed / horizon

    signal =
      cond do
        freshness != :fresh -> "unknown"
        used < target - 5 -> "behind"
        used > target + 5 -> "ahead"
        true -> "on_pace"
      end

    %{
      pool_id: quota.pool_id,
      signal: signal,
      freshness: freshness,
      target_percent: 90,
      target_now_percent: Float.round(target, 1),
      used_percent: Float.round(used, 1),
      interactive_allowance_percent: 10,
      epoch_started_at: DateTime.to_iso8601(start),
      epoch_origin: epoch.origin,
      resets_at: deadline,
      projected_percent: if(elapsed >= 1_800, do: Float.round(initial + (used - initial) * horizon / elapsed, 1))
    }
  end

  def pacing(quota, _epoch, _now) do
    %{
      pool_id: quota && quota.pool_id,
      signal: "unknown",
      target_percent: 90,
      interactive_allowance_percent: 10
    }
  end

  @doc "Tracks weekly epoch rollovers."
  @spec next_epoch(map() | nil, t() | nil, t()) :: map() | nil
  def next_epoch(epoch, previous, %__MODULE__{windows: %{"weekly" => window}, observed_at: at}) do
    old = previous && Map.get(previous.windows, "weekly")
    reset? = old != nil and (window.used_percent + 0.1 < old.used_percent or deadline_changed?(old.resets_at, window.resets_at))

    if is_nil(epoch) or reset? do
      %{
        started_at: at,
        initial_used_percent: window.used_percent,
        origin: if(reset?, do: "observed_reset", else: "first_observation")
      }
    else
      epoch
    end
  end

  def next_epoch(_epoch, _previous, _quota), do: nil

  @doc "Serializes a PoolSnapshot to a JSON-safe map."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = snap) do
    %{
      "pool_id" => snap.pool_id,
      "provider" => Atom.to_string(snap.provider),
      "plan" => snap.plan,
      "observed_at" => DateTime.to_iso8601(snap.observed_at),
      "windows" =>
        Map.new(snap.windows, fn {k, w} ->
          {k,
           %{
             "name" => w.name,
             "used_percent" => w.used_percent,
             "remaining_percent" => w.remaining_percent,
             "window_minutes" => w.window_minutes,
             "resets_at" => w.resets_at
           }}
        end)
    }
  end

  @doc "Deserializes a map back into a PoolSnapshot."
  @spec from_map(map()) :: {:ok, t()} | {:error, term()}
  def from_map(%{"pool_id" => pool_id, "provider" => prov, "observed_at" => at, "windows" => wins} = map)
      when is_binary(pool_id) and is_map(wins) do
    with {:ok, dt, _} <- DateTime.from_iso8601(at),
         {:ok, provider} <- parse_provider(prov) do
      windows =
        Map.new(wins, fn {k, w} ->
          {k,
           %{
             name: w["name"] || k,
             used_percent: to_float(w["used_percent"]),
             remaining_percent: to_float(w["remaining_percent"]),
             window_minutes: w["window_minutes"],
             resets_at: w["resets_at"]
           }}
        end)

      {:ok, %__MODULE__{pool_id: pool_id, provider: provider, plan: map["plan"], observed_at: dt, windows: windows}}
    end
  end

  def from_map(_), do: {:error, :invalid_pool_snapshot}

  defp agy_group_to_snapshot(%{"name" => name, "buckets" => buckets}, observed_at) when is_list(buckets) do
    pool_id = agy_pool_id(name, buckets)

    windows =
      for %{"window" => window_name, "remaining_fraction" => frac} = bucket <- buckets,
          is_number(frac),
          into: %{} do
        rem_pct = clamp_percent(frac * 100.0)
        used_pct = clamp_percent(100.0 - rem_pct)

        {window_name,
         %{
           name: window_name,
           used_percent: used_pct,
           remaining_percent: rem_pct,
           window_minutes: agy_window_minutes(window_name),
           resets_at: parse_resets_at(bucket["reset_time"])
         }}
      end

    if map_size(windows) == 0 do
      nil
    else
      %__MODULE__{pool_id: pool_id, provider: :agy, plan: "agy_200", observed_at: observed_at, windows: windows}
    end
  end

  defp agy_group_to_snapshot(_, _), do: nil

  defp agy_pool_id(name, buckets) do
    down = String.downcase(to_string(name))
    bucket_ids = Enum.map(buckets, &to_string(&1["id"]))

    cond do
      String.contains?(down, "gemini") or Enum.any?(bucket_ids, &String.starts_with?(&1, "gemini-")) -> "agy:gemini"
      String.contains?(down, "claude") or Enum.any?(bucket_ids, &String.starts_with?(&1, "3p-")) -> "agy:3p"
      true -> "agy:" <> String.replace(down, ~r/[^a-z0-9]+/, "_")
    end
  end

  defp agy_window_minutes("weekly"), do: 10_080
  defp agy_window_minutes("daily"), do: 1_440
  defp agy_window_minutes("5h"), do: 300
  defp agy_window_minutes(_), do: nil

  defp codex_window(key, window) do
    used = fetch_field(window, "usedPercent") || fetch_field(window, "used_percent")
    minutes = fetch_field(window, "windowDurationMins") || fetch_field(window, "window_minutes")

    if is_number(used) do
      used_pct = clamp_percent(used / 1)

      %{
        name: codex_window_name(minutes, key),
        used_percent: used_pct,
        remaining_percent: clamp_percent(100.0 - used_pct),
        window_minutes: if(is_integer(minutes), do: minutes),
        resets_at: parse_resets_at(fetch_field(window, "resetsAt") || fetch_field(window, "resets_at"))
      }
    end
  end

  defp codex_window_name(10_080, _), do: "weekly"
  defp codex_window_name(1_440, _), do: "daily"
  defp codex_window_name(m, _) when is_integer(m) and m > 0 and rem(m, 60) == 0, do: "#{div(m, 60)}h"
  defp codex_window_name(m, _) when is_integer(m) and m > 0, do: "#{m}m"
  defp codex_window_name(_, key), do: key

  defp window_state(snapshot, window, now, stale_after_ms) do
    cond do
      is_integer(window.resets_at) and DateTime.to_unix(now) >= window.resets_at -> {:reset, 100.0}
      DateTime.diff(now, snapshot.observed_at, :millisecond) > stale_after_ms -> {:stale, window.remaining_percent}
      true -> {:fresh, window.remaining_percent}
    end
  end

  defp deadline_changed?(old, new) when is_integer(old) and is_integer(new), do: abs(old - new) > 60
  defp deadline_changed?(_, _), do: false

  defp parse_resets_at(sec) when is_integer(sec), do: sec

  defp parse_resets_at(str) when is_binary(str) and str != "" do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> DateTime.to_unix(dt)
      _ -> nil
    end
  end

  defp parse_resets_at(_), do: nil

  defp parse_provider("agy"), do: {:ok, :agy}
  defp parse_provider("claude"), do: {:ok, :claude}
  defp parse_provider("codex"), do: {:ok, :codex}
  defp parse_provider(_), do: {:error, :unknown_provider}

  defp clamp_percent(val), do: val |> max(0.0) |> min(100.0) |> Float.round(2)
  defp to_float(v) when is_float(v), do: v
  defp to_float(v) when is_integer(v), do: v * 1.0
  defp to_float(_), do: 0.0

  defp fetch_field(map, key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, String.to_atom(key))
    end
  rescue
    ArgumentError -> nil
  end
end
