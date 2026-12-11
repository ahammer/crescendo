defmodule CrescendoMaster.Scheduling do
  @moduledoc """
  Pure weighted stride scheduler across managed projects, supporting project caps
  and `none | project | global` research exclusivity without banking idle credit.
  """

  @type project :: %{
          weight: pos_integer(),
          cap: pos_integer() | nil,
          exclusive: String.t(),
          pass: float(),
          demand: non_neg_integer(),
          held: %{optional(String.t()) => atom()}
        }

  @type t :: %{
          slots: pos_integer(),
          projects: %{optional(String.t()) => project()},
          reservation: %{project: String.t(), until_ms: integer()} | nil
        }

  @reservation_ms 90_000

  @spec new(pos_integer(), [{String.t(), pos_integer(), pos_integer() | nil, String.t()}]) :: t()
  def new(slots, projects) do
    %{
      slots: max(slots, 1),
      projects:
        Map.new(projects, fn {id, weight, cap, exclusive} ->
          w = max(weight || 1, 1)
          {id, %{weight: w, cap: cap, exclusive: exclusive || "project", pass: 1 / w, demand: 0, held: %{}}}
        end),
      reservation: nil
    }
  end

  @spec set_slots(t(), pos_integer()) :: t()
  def set_slots(schedule, slots), do: %{schedule | slots: max(slots, 1)}

  @spec ensure_project(t(), String.t(), pos_integer(), pos_integer() | nil, String.t()) :: t()
  def ensure_project(schedule, id, weight, cap, exclusive) do
    if Map.has_key?(schedule.projects, id) do
      schedule
    else
      w = max(weight || 1, 1)
      put_in(schedule.projects[id], %{weight: w, cap: cap, exclusive: exclusive || "project", pass: 1 / w, demand: 0, held: %{}})
    end
  end

  @spec acquire(t(), String.t(), String.t(), atom(), integer()) :: {:ok, t()} | {:wait, String.t(), t()}
  def acquire(schedule, id, item, class, now_ms) do
    schedule = schedule |> expire_reservation(now_ms) |> activate(id)
    project = Map.fetch!(schedule.projects, id)

    cond do
      Map.has_key?(project.held, item) ->
        {:ok, schedule}

      reason = exclusive_block(schedule, id) ->
        {:wait, reason, schedule}

      class == :research and project.exclusive == "global" ->
        if used(schedule) == 0 do
          {:ok, schedule |> Map.put(:reservation, nil) |> grant(id, item, :global_research)}
        else
          {:wait, "waiting for cluster idle for global research",
           %{schedule | reservation: %{project: id, until_ms: now_ms + @reservation_ms}}}
        end

      used(schedule) >= schedule.slots ->
        {:wait, "all #{schedule.slots} cluster slots are busy", schedule}

      project.cap != nil and map_size(project.held) >= project.cap ->
        {:wait, "#{id} is at its cap of #{project.cap}", schedule}

      favored = favored_rival(schedule, id) ->
        {:wait, "next slot belongs to #{favored}", schedule}

      true ->
        {:ok, grant(schedule, id, item, class)}
    end
  end

  @spec release(t(), String.t(), String.t()) :: t()
  def release(schedule, id, item) do
    case schedule.projects do
      %{^id => project} -> put_in(schedule.projects[id], %{project | held: Map.delete(project.held, item)})
      _ -> schedule
    end
  end

  @spec report_demand(t(), String.t(), non_neg_integer()) :: t()
  def report_demand(schedule, id, demand) do
    case schedule.projects do
      %{^id => _} ->
        schedule = if demand > 0, do: activate(schedule, id), else: schedule
        put_in(schedule.projects[id].demand, demand)

      _ ->
        schedule
    end
  end

  @spec used(t()) :: non_neg_integer()
  def used(schedule), do: schedule.projects |> Map.values() |> Enum.map(&map_size(&1.held)) |> Enum.sum()

  defp exclusive_block(schedule, id) do
    cond do
      rival = global_research(schedule, id) -> "#{rival} holds global research exclusivity"
      match?(%{project: other} when other != id, schedule.reservation) -> "reserved for #{schedule.reservation.project} global research"
      true -> nil
    end
  end

  defp global_research(schedule, id) do
    Enum.find_value(schedule.projects, fn {other, p} ->
      if other != id and :global_research in Map.values(p.held), do: other
    end)
  end

  defp expire_reservation(%{reservation: %{until_ms: u}} = s, now) when now >= u, do: %{s | reservation: nil}
  defp expire_reservation(s, _now), do: s

  defp favored_rival(schedule, id) do
    own = turn(Map.fetch!(schedule.projects, id))

    schedule.projects
    |> Enum.filter(fn {other, p} -> other != id and competing?(p) and turn(p) < own end)
    |> Enum.min_by(fn {_, p} -> turn(p) end, fn -> nil end)
    |> case do
      nil -> nil
      {other, _} -> other
    end
  end

  defp turn(p), do: {p.pass, -p.weight}
  defp competing?(p), do: p.demand > 0 and (is_nil(p.cap) or map_size(p.held) < p.cap)
  defp active?(p), do: p.demand > 0 or p.held != %{}

  defp activate(schedule, id) do
    p = Map.fetch!(schedule.projects, id)

    if active?(p) do
      schedule
    else
      min_virtual =
        schedule.projects
        |> Enum.filter(fn {other, op} -> other != id and active?(op) end)
        |> Enum.map(fn {_, op} -> op.pass - 1 / op.weight end)
        |> Enum.min(fn -> nil end)

      if min_virtual, do: put_in(schedule.projects[id].pass, max(p.pass, min_virtual + 1 / p.weight)), else: schedule
    end
  end

  defp grant(schedule, id, item, class) do
    p = Map.fetch!(schedule.projects, id)
    put_in(schedule.projects[id], %{p | pass: p.pass + 1 / p.weight, held: Map.put(p.held, item, class)})
  end
end
