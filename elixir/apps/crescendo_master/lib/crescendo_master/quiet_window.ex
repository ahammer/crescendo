defmodule CrescendoMaster.QuietWindow do
  @moduledoc """
  Generalized optional per-node Quiet Window schedule (e.g. Linux GPU 03:00–04:00
  performance acceptance window) without restricting other nodes in the cluster.
  """

  @type config :: %{
          start: String.t(),
          end: String.t(),
          utc_offset_hours: integer(),
          drain_minutes: non_neg_integer()
        }

  @type phase :: :idle | :preparing | :active

  @doc "Evaluates the phase (`:idle | :preparing | :active`) of a node's optional quiet window at `now`."
  @spec observe(map() | nil, DateTime.t()) :: %{phase: phase(), starts_min: integer() | nil, ends_min: integer() | nil}
  def observe(window, now \\ DateTime.utc_now())
  def observe(nil, _now), do: %{phase: :idle, starts_min: nil, ends_min: nil}

  def observe(window, %DateTime{} = now) when is_map(window) do
    start_str = to_string(get_field(window, :start, ""))
    end_str = to_string(get_field(window, :end, ""))
    offset_h = get_field(window, :utc_offset_hours, 0)
    drain_min = get_field(window, :drain_minutes, 30)

    with {:ok, s_min} <- parse_hhmm(start_str),
         {:ok, e_min} <- parse_hhmm(end_str),
         true <- e_min > s_min do
      local = DateTime.add(now, offset_h * 3600, :second)
      cur_min = local.hour * 60 + local.minute
      %{phase: classify_phase(cur_min, s_min, e_min, drain_min), starts_min: s_min, ends_min: e_min}
    else
      _ -> %{phase: :idle, starts_min: nil, ends_min: nil}
    end
  end

  defp classify_phase(cur, s_min, e_min, _drain) when cur >= s_min and cur < e_min, do: :active
  defp classify_phase(cur, s_min, _e_min, drain) when cur >= s_min - drain and cur < s_min, do: :preparing
  defp classify_phase(_cur, _s_min, _e_min, _drain), do: :idle

  defp get_field(map, key, default), do: Map.get(map, key, Map.get(map, Atom.to_string(key), default))

  defp parse_hhmm(str) do
    case Regex.run(~r/\A([01][0-9]|2[0-3]):([0-5][0-9])\z/, str) do
      [_, h, m] -> {:ok, String.to_integer(h) * 60 + String.to_integer(m)}
      _ -> :error
    end
  end
end
