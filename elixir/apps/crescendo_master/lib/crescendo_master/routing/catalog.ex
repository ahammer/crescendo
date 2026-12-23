defmodule CrescendoMaster.Routing.Catalog do
  @moduledoc """
  Canonical capability tiers (`tier_0`..`tier_3`) and 4-pool role boundaries:

  - `claude` (Claude Code CLI primary): weighted Frontier & delivery pool (`claude-opus-5-6`
    medium/high/xhigh on tiers 1-3, `claude-sonnet-5-5` low on tier 0), Report Cards, reviews,
    council, escalation.
  - `codex` ($100 Pro Lite): primary weighted Frontier & delivery pool (`gpt-6.3-astra` medium/high/xhigh),
    Report Cards, reviews, council, escalation.
  - `agy:gemini` ($200 primary): routine delivery & fast triage (`gemini-helium-medium`),
    standard-to-Frontier Orchestrator (`gemini-pro-orchestrator-neon` pairing `gemini-4-neon-xhigh`
    coordinator with tier-scaled `gemini-helium-{medium,high,xhigh}` worker), cross-family reviews,
    helpers, research fallback, matrix verify, council.
  - `agy:3p` ($200 AGY Claude bucket): implementation spillover (`claude-sonnet/opus-5-5`),
    reviews, council, escalation.
  """

  @type tier :: 0 | 1 | 2 | 3
  @type role ::
          :delivery
          | :delivery_spillover
          | :triage
          | :helper
          | :research
          | :scorecard
          | :matrix_verify
          | :reviewer
          | :council_panelist
          | :council_chair
          | :escalation

  @type route_spec :: %{
          required(:provider) => atom(),
          required(:pool_id) => String.t(),
          required(:model) => String.t(),
          required(:effort) => String.t(),
          required(:family) => atom(),
          optional(:settings_json) => map() | nil
        }

  @orchestrator_planner "gemini-4-neon-xhigh"

  @pool_allowed_roles %{
    "agy:gemini" =>
      MapSet.new([
        :delivery,
        :delivery_spillover,
        :triage,
        :helper,
        :research,
        :scorecard,
        :matrix_verify,
        :council_panelist,
        :council_chair,
        :reviewer,
        :escalation
      ]),
    "agy:3p" => MapSet.new([:delivery_spillover, :reviewer, :council_panelist, :escalation]),
    "claude" =>
      MapSet.new([
        :delivery,
        :delivery_spillover,
        :triage,
        :helper,
        :research,
        :scorecard,
        :matrix_verify,
        :council_panelist,
        :council_chair,
        :reviewer,
        :escalation
      ]),
    "codex" =>
      MapSet.new([
        :delivery,
        :delivery_spillover,
        :triage,
        :helper,
        :research,
        :scorecard,
        :matrix_verify,
        :council_panelist,
        :council_chair,
        :reviewer,
        :escalation
      ])
  }

  @tiers %{
    0 => %{
      "agy:gemini" => %{provider: :agy, pool_id: "agy:gemini", model: "gemini-helium-medium", effort: "medium", family: :gemini},
      "agy:3p" => %{provider: :agy, pool_id: "agy:3p", model: "claude-sonnet-5-5-low", effort: "low", family: :claude},
      "claude" => %{provider: :claude, pool_id: "claude", model: "claude-sonnet-5-5", effort: "low", family: :claude},
      "codex" => %{provider: :codex, pool_id: "codex", model: "gpt-6-luna", effort: "medium", family: :openai}
    },
    1 => %{
      "agy:gemini" => %{
        provider: :agy,
        pool_id: "agy:gemini",
        model: "gemini-pro-orchestrator-neon",
        effort: "medium",
        family: :gemini,
        settings_json: %{"orchestrator" => %{"planner" => @orchestrator_planner, "executor" => "gemini-helium-medium"}}
      },
      "agy:3p" => %{provider: :agy, pool_id: "agy:3p", model: "claude-sonnet-5-5-medium", effort: "medium", family: :claude},
      "claude" => %{provider: :claude, pool_id: "claude", model: "claude-opus-5-6", effort: "medium", family: :claude},
      "codex" => %{provider: :codex, pool_id: "codex", model: "gpt-6.3-astra", effort: "medium", family: :openai}
    },
    2 => %{
      "agy:gemini" => %{
        provider: :agy,
        pool_id: "agy:gemini",
        model: "gemini-pro-orchestrator-neon",
        effort: "high",
        family: :gemini,
        settings_json: %{"orchestrator" => %{"planner" => @orchestrator_planner, "executor" => "gemini-helium-high"}}
      },
      "agy:3p" => %{provider: :agy, pool_id: "agy:3p", model: "claude-opus-5-5-medium", effort: "medium", family: :claude},
      "claude" => %{provider: :claude, pool_id: "claude", model: "claude-opus-5-6", effort: "high", family: :claude},
      "codex" => %{provider: :codex, pool_id: "codex", model: "gpt-6.3-astra", effort: "high", family: :openai}
    },
    3 => %{
      "agy:gemini" => %{
        provider: :agy,
        pool_id: "agy:gemini",
        model: "gemini-pro-orchestrator-neon",
        effort: "xhigh",
        family: :gemini,
        settings_json: %{"orchestrator" => %{"planner" => @orchestrator_planner, "executor" => "gemini-helium-xhigh"}}
      },
      "agy:3p" => %{provider: :agy, pool_id: "agy:3p", model: "claude-opus-5-5-high", effort: "high", family: :claude},
      "claude" => %{provider: :claude, pool_id: "claude", model: "claude-opus-5-6", effort: "xhigh", family: :claude},
      "codex" => %{provider: :codex, pool_id: "codex", model: "gpt-6.3-astra", effort: "xhigh", family: :openai}
    }
  }

  @doc "Returns true iff `pool_id` is authorized to execute `role`."
  @spec role_allowed?(String.t(), role()) :: boolean()
  def role_allowed?(pool_id, role) when is_binary(pool_id) and is_atom(role) do
    case Map.fetch(@pool_allowed_roles, pool_id) do
      {:ok, allowed} -> MapSet.member?(allowed, role)
      :error -> false
    end
  end

  @doc "Returns the concrete model route for `{tier, pool_id}`."
  @spec route_for(tier(), String.t()) :: {:ok, route_spec()} | {:error, term()}
  def route_for(tier, pool_id) when tier in 0..3 and is_binary(pool_id) do
    case get_in(@tiers, [tier, pool_id]) do
      %{} = spec -> {:ok, spec}
      nil -> {:error, {:unknown_tier_pool, tier, pool_id}}
    end
  end

  @doc "Default ordered pool list for a given role across primary pools (`claude`, `codex`, `agy:gemini`) and `agy:3p` spillover."
  @spec pools_for_role(role()) :: [String.t()]
  def pools_for_role(:delivery), do: ["claude", "codex", "agy:gemini", "agy:3p"]
  def pools_for_role(:triage), do: ["agy:gemini", "codex", "claude", "agy:3p"]
  def pools_for_role(:helper), do: ["agy:gemini", "codex", "claude"]
  def pools_for_role(:research), do: ["claude", "codex", "agy:gemini", "agy:3p"]
  def pools_for_role(:scorecard), do: ["claude", "codex", "agy:gemini", "agy:3p"]
  def pools_for_role(:matrix_verify), do: ["agy:gemini", "codex", "claude"]
  def pools_for_role(:council_chair), do: ["claude", "codex", "agy:gemini"]
  def pools_for_role(:reviewer), do: ["claude", "codex", "agy:3p", "agy:gemini"]
  def pools_for_role(:escalation), do: ["claude", "codex", "agy:3p", "agy:gemini"]
  def pools_for_role(:council_panelist), do: ["claude", "codex", "agy:gemini", "agy:3p"]
  def pools_for_role(_), do: ["agy:gemini"]

  @doc "Default 3-way traffic weights across primary healthy `:delivery` pools."
  @spec delivery_weights() :: %{String.t() => pos_integer()}
  def delivery_weights, do: %{"claude" => 34, "codex" => 33, "agy:gemini" => 33}

  @doc "Infers the model family (`:gemini`, `:claude`, `:openai`) from a model slug or provider."
  @spec family_of(String.t() | nil, atom() | String.t() | nil) :: atom()
  def family_of(model, provider \\ nil) do
    m = String.downcase(to_string(model || ""))
    p = String.downcase(to_string(provider || ""))

    cond do
      String.contains?(m, "claude") or String.contains?(m, "sonnet") or String.contains?(m, "opus") or p == "claude" -> :claude
      String.contains?(m, "gpt") or p == "codex" -> :openai
      true -> :gemini
    end
  end
end
