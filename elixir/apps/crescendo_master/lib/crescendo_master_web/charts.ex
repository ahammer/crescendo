defmodule CrescendoMasterWeb.Charts do
  @moduledoc """
  Pure-Elixir inline SVG chart generators and human-readable telemetry formatters
  for Crescendo v2's zero-dependency Phoenix LiveView dashboard.
  """

  @doc "Builds structured bar & cumulative-line geometry for the hourly throughput SVG chart."
  @spec throughput_geometry([map()]) :: map()
  def throughput_geometry(hourly) when is_list(hourly) do
    width = 560
    height = 150
    pad_l = 30
    pad_r = 30
    pad_t = 14
    pad_b = 24
    plot_w = width - pad_l - pad_r
    plot_h = height - pad_t - pad_b
    count = max(length(hourly), 1)
    max_bar = hourly |> Enum.map(&(&1.done + &1.retired)) |> Enum.max(fn -> 0 end) |> max(1)
    max_cum = hourly |> Enum.map(& &1.cumulative_done) |> Enum.max(fn -> 0 end) |> max(1)
    step = plot_w / count
    bar_w = max(step * 0.65, 3.0)

    bars =
      hourly
      |> Enum.with_index()
      |> Enum.map(fn {b, idx} ->
        x = Float.round(pad_l + idx * step + (step - bar_w) / 2, 1)
        done_h = Float.round(b.done / max_bar * plot_h, 1)
        ret_h = Float.round(b.retired / max_bar * plot_h, 1)
        done_y = Float.round(pad_t + plot_h - done_h, 1)
        ret_y = Float.round(done_y - ret_h, 1)
        cx = Float.round(pad_l + idx * step + step / 2, 1)
        cum_y = Float.round(pad_t + plot_h - b.cumulative_done / max_cum * plot_h, 1)

        %{
          x: x,
          bar_w: Float.round(bar_w, 1),
          done: b.done,
          retired: b.retired,
          done_y: done_y,
          done_h: done_h,
          ret_y: ret_y,
          ret_h: ret_h,
          cx: cx,
          cum_y: cum_y,
          cumulative_done: b.cumulative_done,
          label: b.label,
          runs: b.runs
        }
      end)

    cum_points = Enum.map_join(bars, " ", fn b -> "#{b.cx},#{b.cum_y}" end)
    tick_indices = label_indices(length(hourly))

    ticks =
      for idx <- tick_indices, b = Enum.at(bars, idx), b != nil do
        %{x: b.cx, label: b.label}
      end

    %{
      width: width,
      height: height,
      pad_l: pad_l,
      pad_t: pad_t,
      plot_h: plot_h,
      baseline_y: pad_t + plot_h,
      max_bar: max_bar,
      max_cum: max_cum,
      bars: bars,
      cum_points: cum_points,
      ticks: ticks
    }
  end

  @doc "Builds SVG polyline/area coordinates for active leases vs online slots from `progress_samples`."
  @spec utilization_geometry([map()]) :: map()
  def utilization_geometry(samples) when is_list(samples) do
    width = 560
    height = 140
    pad_l = 30
    pad_r = 16
    pad_t = 14
    pad_b = 24
    plot_w = width - pad_l - pad_r
    plot_h = height - pad_t - pad_b
    max_slots = samples |> Enum.map(&max(&1.online_slots || 0, &1.active_leases || 0)) |> Enum.max(fn -> 1 end) |> max(1)
    baseline_y = pad_t + plot_h

    pts =
      case samples do
        [] ->
          []

        [single] ->
          [
            sample_point(single, pad_l, plot_h, pad_t, max_slots),
            sample_point(single, pad_l + plot_w, plot_h, pad_t, max_slots)
          ]

        many ->
          denom = max(length(many) - 1, 1)

          many
          |> Enum.with_index()
          |> Enum.map(fn {s, idx} ->
            x = Float.round(pad_l + idx / denom * plot_w, 1)
            sample_point(s, x, plot_h, pad_t, max_slots)
          end)
      end

    active_line = Enum.map_join(pts, " ", &"#{&1.x},#{&1.active_y}")
    slots_line = Enum.map_join(pts, " ", &"#{&1.x},#{&1.slots_y}")

    active_area =
      if pts == [] do
        ""
      else
        first_x = hd(pts).x
        last_x = List.last(pts).x
        "#{first_x},#{baseline_y} #{active_line} #{last_x},#{baseline_y}"
      end

    %{
      width: width,
      height: height,
      pad_l: pad_l,
      pad_t: pad_t,
      baseline_y: baseline_y,
      max_slots: max_slots,
      active_line: active_line,
      active_area: active_area,
      slots_line: slots_line,
      has_data: pts != []
    }
  end

  @doc "Builds SVG polyline coordinates for Master disk % used and primary quota pool % remaining."
  @spec disk_and_quota_geometry([map()], map()) :: map()
  def disk_and_quota_geometry(samples, watermarks \\ %{}) when is_list(samples) do
    width = 560
    height = 140
    pad_l = 32
    pad_r = 16
    pad_t = 14
    pad_b = 24
    plot_w = width - pad_l - pad_r
    plot_h = height - pad_t - pad_b
    baseline_y = pad_t + plot_h
    soft_pct = Map.get(watermarks, :soft_used_percent, 80.0)
    hard_pct = Map.get(watermarks, :hard_used_percent, 92.0)

    pts =
      case samples do
        [] ->
          []

        [single] ->
          [
            pct_point(single, pad_l, pad_t, plot_h),
            pct_point(single, pad_l + plot_w, pad_t, plot_h)
          ]

        many ->
          denom = max(length(many) - 1, 1)

          many
          |> Enum.with_index()
          |> Enum.map(fn {s, idx} ->
            x = Float.round(pad_l + idx / denom * plot_w, 1)
            pct_point(s, x, pad_t, plot_h)
          end)
      end

    disk_line =
      pts
      |> Enum.filter(&(&1.disk_y != nil))
      |> Enum.map_join(" ", &"#{&1.x},#{&1.disk_y}")

    gemini_line =
      pts
      |> Enum.filter(&(&1.gemini_y != nil))
      |> Enum.map_join(" ", &"#{&1.x},#{&1.gemini_y}")

    codex_line =
      pts
      |> Enum.filter(&(&1.codex_y != nil))
      |> Enum.map_join(" ", &"#{&1.x},#{&1.codex_y}")

    %{
      width: width,
      height: height,
      pad_l: pad_l,
      pad_t: pad_t,
      plot_w: plot_w,
      baseline_y: baseline_y,
      soft_y: Float.round(pad_t + plot_h * (1.0 - soft_pct / 100.0), 1),
      hard_y: Float.round(pad_t + plot_h * (1.0 - hard_pct / 100.0), 1),
      soft_pct: soft_pct,
      hard_pct: hard_pct,
      disk_line: disk_line,
      gemini_line: gemini_line,
      codex_line: codex_line,
      has_data: disk_line != "" or gemini_line != "" or codex_line != ""
    }
  end

  @doc "Builds a pillar-by-cycle status matrix from recent cycles' Report Cards (oldest -> newest)."
  @spec pillar_trend_matrix([map()]) :: %{cycles: [map()], rows: [map()]}
  def pillar_trend_matrix(cycles) when is_list(cycles) do
    with_rc =
      cycles
      |> Enum.filter(fn c -> Ecto.assoc_loaded?(c.report_card) and c.report_card != nil and map_size(c.report_card.ratings || %{}) > 0 end)
      |> Enum.reverse()

    pillars =
      with_rc
      |> Enum.flat_map(fn c -> Map.keys(c.report_card.ratings || %{}) end)
      |> Enum.uniq()
      |> Enum.sort()

    rows =
      Enum.map(pillars, fn area ->
        cells =
          Enum.map(with_rc, fn c ->
            rating = Map.get(c.report_card.ratings || %{}, area, %{})

            %{
              cycle_number: c.cycle_number,
              status: to_string(rating["status"] || "unassessed"),
              observed: to_string(rating["observed"] || ""),
              gap: to_string(rating["gap"] || "")
            }
          end)

        %{area: area, cells: cells}
      end)

    %{cycles: with_rc, rows: rows}
  end

  @doc "Formats a byte count into a compact human-readable string (e.g. `682.4 GB`, `14.2 MB`)."
  @spec format_bytes(integer() | float() | nil) :: String.t()
  def format_bytes(nil), do: "-"

  def format_bytes(bytes) when is_number(bytes) do
    cond do
      bytes >= 1_073_741_824 -> "#{Float.round(bytes / 1_073_741_824, 1)} GB"
      bytes >= 1_048_576 -> "#{Float.round(bytes / 1_048_576, 1)} MB"
      bytes >= 1_024 -> "#{Float.round(bytes / 1_024, 1)} KB"
      true -> "#{round(bytes)} B"
    end
  end

  @doc "Formats a duration in seconds as a compact string (`1h 12m`, `4m 08s`, `42s`)."
  @spec format_duration(integer() | nil) :: String.t()
  def format_duration(nil), do: "-"

  def format_duration(sec) when is_integer(sec) do
    s = max(sec, 0)

    cond do
      s >= 3600 -> "#{div(s, 3600)}h #{div(rem(s, 3600), 60)}m"
      s >= 60 -> "#{div(s, 60)}m #{String.pad_leading(Integer.to_string(rem(s, 60)), 2, "0")}s"
      true -> "#{s}s"
    end
  end

  @doc "Formats a DateTime or ISO-8601 timestamp as relative time from `now` (e.g., `3m ago`)."
  @spec format_relative_time(DateTime.t() | String.t() | nil, DateTime.t()) :: String.t()
  def format_relative_time(ts, now \\ DateTime.utc_now())

  def format_relative_time(nil, _now), do: "-"

  def format_relative_time(iso, now) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> format_relative_time(dt, now)
      _ -> iso
    end
  end

  def format_relative_time(%DateTime{} = dt, now) do
    diff = max(DateTime.diff(now, dt, :second), 0)

    cond do
      diff < 60 -> "#{diff}s ago"
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86_400 -> "#{div(diff, 3600)}h ago"
      true -> "#{div(diff, 86_400)}d ago"
    end
  end

  defp sample_point(s, x, plot_h, pad_t, max_slots) do
    active_y = Float.round(pad_t + plot_h - min(s.active_leases || 0, max_slots) / max_slots * plot_h, 1)
    slots_y = Float.round(pad_t + plot_h - min(s.online_slots || 0, max_slots) / max_slots * plot_h, 1)
    %{x: x, active_y: active_y, slots_y: slots_y}
  end

  defp pct_point(s, x, pad_t, plot_h) do
    disk_pct = s.master_disk_used_percent
    q = s.quota_remaining || %{}
    gemini = q["agy:gemini"]
    codex = q["codex"]

    %{
      x: x,
      disk_y: pct_to_y(disk_pct, pad_t, plot_h),
      gemini_y: pct_to_y(gemini, pad_t, plot_h),
      codex_y: pct_to_y(codex, pad_t, plot_h)
    }
  end

  defp pct_to_y(val, pad_t, plot_h) when is_number(val) do
    clamped = val |> max(0.0) |> min(100.0)
    Float.round(pad_t + plot_h * (1.0 - clamped / 100.0), 1)
  end

  defp pct_to_y(_, _, _), do: nil

  defp label_indices(0), do: []
  defp label_indices(n) when n <= 6, do: Enum.to_list(0..(n - 1))

  defp label_indices(n) do
    step = max(div(n, 6), 1)
    indices = Enum.take_every(0..(n - 1), step)
    if List.last(indices) == n - 1, do: indices, else: indices ++ [n - 1]
  end
end
