defmodule CrescendoCore.Pricing do
  @moduledoc """
  API-equivalent USD micro-dollar cost estimator across AGY (Gemini & 3p Claude),
  direct Claude, and Codex token usage. Marked as estimates separate from subscription billing.
  """

  # Rates in USD per 1M tokens: {input, cached_input, output}
  @rates [
    {"gemini-4-hydrogen", {0.25, 0.025, 1.50}},
    {"gemini-helium", {0.35, 0.035, 2.00}},
    {"gemini-pro-orchestrator-neon", {1.25, 0.125, 6.00}},
    {"gemini-pro-orchestrator", {0.80, 0.08, 3.50}},
    {"gemini-4-carbon", {1.25, 0.125, 5.00}},
    {"gemini-4-neon", {2.50, 0.25, 12.00}},
    {"claude-sonnet", {3.00, 0.30, 15.00}},
    {"claude-opus-5-6", {4.00, 0.20, 20.00}},
    {"claude-opus", {15.00, 1.50, 75.00}},
    {"gpt-6-luna", {0.40, 0.04, 1.60}},
    {"gpt-6.1-terra", {1.50, 0.15, 6.00}},
    {"gpt-6.2-sol", {2.50, 0.25, 10.00}},
    {"gpt-6.3-astra", {3.00, 0.30, 15.00}},
    {"gpt-6.2-astra", {6.00, 0.60, 24.00}},
    {"gpt-6-astra", {10.00, 1.00, 40.00}}
  ]

  @doc "Estimates API-equivalent cost in micro-USD (`1_000_000 == $1.00`) for `model` and `usage`."
  @spec estimate_micro_usd(String.t() | nil, map() | nil) :: non_neg_integer()
  def estimate_micro_usd(_model, nil), do: 0

  def estimate_micro_usd(model, usage) when is_map(usage) do
    {in_rate, cache_rate, out_rate} = rate_for(model)
    input = num(usage, :input_tokens)
    cached = num(usage, :cache_read_tokens)
    billable_in = max(input - cached, 0)
    output = num(usage, :output_tokens) + num(usage, :thinking_tokens)

    # USD per 1M tokens * tokens = micro-USD directly!
    round(billable_in * in_rate + cached * cache_rate + output * out_rate)
  end

  defp rate_for(nil), do: {1.50, 0.15, 6.00}

  defp rate_for(model) do
    down = String.downcase(to_string(model))

    case Enum.find(@rates, fn {prefix, _} -> String.contains?(down, prefix) end) do
      {_, rate} -> rate
      nil -> {1.50, 0.15, 6.00}
    end
  end

  defp num(map, key) do
    val = Map.get(map, key) || Map.get(map, Atom.to_string(key)) || 0
    if is_integer(val) and val > 0, do: val, else: 0
  end
end
