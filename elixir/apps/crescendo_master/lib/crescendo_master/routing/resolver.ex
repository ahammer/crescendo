defmodule CrescendoMaster.Routing.Resolver do
  @moduledoc """
  Multi-provider Intelligence Gain v2 router.

  1. Maps `(complexity, risk)` + deterministic `gain` (`0.0..2.0`) -> target capability tier (`0..3`).
  2. Gates `tier_3` behind unified `FrontierMode` (enabled by default; visibly capping to `tier_2` when off).
  3. Selects provider pool respecting strict `$20` plan protection (`claude` & `codex` NEVER take
     `:delivery` or `:delivery_spillover`), spilling over `agy:gemini -> agy:3p` when `agy:gemini`
     dips below its soft threshold, and switching model family on stuck retries (`attempt >= 2`).
  """

  alias CrescendoMaster.Routing.Catalog

  @type decision :: %{
          provider: atom(),
          pool_id: String.t(),
          model: String.t(),
          effort: String.t(),
          family: atom(),
          tier: Catalog.tier(),
          requested_tier: Catalog.tier(),
          cap_reason: String.t() | nil,
          spillover_reason: String.t() | nil,
          role: Catalog.role()
        }

  @doc """
  Resolves a concrete provider/model/effort decision for a task.

  Options:
  - `:gain` (float `0.0..2.0`, default `1.0`)
  - `:frontier_enabled` (boolean, default `true`)
  - `:pool_states` (map `%{pool_id => :ok | :soft_limit | :paused}`)
  - `:attempt` (pos_integer, default `1`)
  - `:previous_family` (atom | nil — used to prefer a distinct family on retry escalation or review)
  - `:exclude_families` ([atom], default `[]`)
  - `:pinned_pool` (String.t() | nil)
  """
  @spec resolve(map(), Catalog.role(), term(), keyword()) :: {:ok, decision()} | {:wait, String.t()} | {:error, term()}
  def resolve(profile, role, identity, opts \\ []) when is_map(profile) and is_atom(role) do
    gain = Keyword.get(opts, :gain, 1.0)
    frontier? = Keyword.get(opts, :frontier_enabled, true)
    pool_states = Keyword.get(opts, :pool_states, %{})
    attempt = Keyword.get(opts, :attempt, 1)
    previous_family = Keyword.get(opts, :previous_family)
    exclude_families = Keyword.get(opts, :exclude_families, [])
    pinned_pool = Keyword.get(opts, :pinned_pool)

    effective_role = if role == :delivery and attempt >= 2, do: :escalation, else: role
    base_tier = base_tier(profile, attempt, frontier?)
    requested_tier = apply_gain(base_tier, gain, identity, role)
    capped? = requested_tier == 3 and not frontier?
    effective_tier = if capped?, do: 2, else: requested_tier

    candidates = candidate_pools(effective_role, pinned_pool)

    case pick_pool(candidates, effective_tier, effective_role, pool_states, previous_family, exclude_families) do
      {:ok, spec, spillover_reason} ->
        {:ok,
         %{
           provider: spec.provider,
           pool_id: spec.pool_id,
           model: spec.model,
           effort: spec.effort,
           family: spec.family,
           tier: effective_tier,
           requested_tier: requested_tier,
           cap_reason: if(capped?, do: "frontier_mode_off"),
           spillover_reason: spillover_reason,
           role: effective_role
         }}

      {:wait, reason} ->
        {:wait, reason}
    end
  end

  defp base_tier(profile, attempt, frontier?) do
    complexity = to_string(profile[:complexity] || profile["complexity"] || "standard")
    risk = to_string(profile[:risk] || profile["risk"] || "normal")

    base = complexity_tier(complexity)
    base = if risk == "high", do: max(base, 1), else: base
    bumped = if attempt >= 2, do: min(base + 1, 3), else: base
    if frontier?, do: max(bumped, 2), else: bumped
  end

  defp complexity_tier("routine"), do: 0
  defp complexity_tier("standard"), do: 1
  defp complexity_tier("complex"), do: 2
  defp complexity_tier("exceptional"), do: 3
  defp complexity_tier(_), do: 1

  defp apply_gain(base, gain, identity, role) do
    target = if gain <= 1.0, do: base * gain, else: base + (gain - 1.0) * (3 - base)
    lower = floor(target)
    <<fraction::unsigned-64, _::binary>> = :crypto.hash(:sha256, :erlang.term_to_binary({"gain-v2", identity, role}))
    bump = if fraction / 18_446_744_073_709_551_616 < target - lower, do: 1, else: 0
    min(3, max(0, lower + bump))
  end

  defp candidate_pools(_role, pinned) when is_binary(pinned) and pinned != "", do: [pinned]
  defp candidate_pools(role, _), do: Catalog.pools_for_role(role)

  defp pick_pool(pools, tier, role, pool_states, previous_family, exclude_families) do
    # First pass: strictly authorized + healthy (`:ok`) pools, preferring distinct family on retry/review.
    eligible =
      pools
      |> Enum.with_index()
      |> Enum.filter(fn {pool_id, idx} ->
        check_role = if role == :delivery and idx > 0, do: :delivery_spillover, else: role
        Catalog.role_allowed?(pool_id, check_role)
      end)
      |> Enum.flat_map(fn {pool_id, idx} ->
        case Catalog.route_for(tier, pool_id) do
          {:ok, spec} -> [{pool_id, idx, spec, Map.get(pool_states, pool_id, :ok)}]
          _ -> []
        end
      end)
      |> Enum.reject(fn {_pool, _idx, spec, _st} -> spec.family in exclude_families end)

    # Prefer distinct family when previous_family is set (e.g. stuck retry escalation or review).
    ordered =
      if previous_family do
        Enum.sort_by(eligible, fn {_p, idx, spec, st} ->
          {status_rank(st), if(spec.family == previous_family, do: 1, else: 0), idx}
        end)
      else
        Enum.sort_by(eligible, fn {_p, idx, _spec, st} -> {status_rank(st), idx} end)
      end

    case Enum.find(ordered, fn {_p, _idx, _spec, st} -> st in [:ok, :soft_limit] end) do
      nil ->
        {:wait, "no healthy authorized provider pool available for role #{role}"}

      {pool_id, idx, spec, st} ->
        spillover =
          cond do
            idx > 0 -> "spilled_over_to_#{pool_id}"
            st == :soft_limit -> "soft_limit_fallback_#{pool_id}"
            true -> nil
          end

        {:ok, spec, spillover}
    end
  end

  defp status_rank(:ok), do: 0
  defp status_rank(:soft_limit), do: 1
  defp status_rank(:paused), do: 2
end
