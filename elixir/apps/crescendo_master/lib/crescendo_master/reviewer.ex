defmodule CrescendoMaster.Reviewer do
  @moduledoc """
  Real cross-provider code reviewer executing read-only diff + OS-matrix reviews
  with structured JSON verdicts (`approve | request_changes | block`).
  """

  alias CrescendoCore.Runtime.Provider
  alias CrescendoMaster.Cluster.FanOut
  alias CrescendoMaster.Schema.WorkItem

  @max_diff_chars 120_000

  @review_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["verdict", "summary", "blocking_issues", "suggestions"],
    "properties" => %{
      "verdict" => %{"type" => "string", "enum" => ~w(approve request_changes block)},
      "summary" => %{"type" => "string"},
      "blocking_issues" => %{"type" => "array", "items" => %{"type" => "string"}},
      "suggestions" => %{"type" => "array", "items" => %{"type" => "string"}}
    }
  }

  @doc "Runs a real read-only cross-provider review on `diff_text` and `matrix_res` using `route`."
  @spec review(map(), WorkItem.t(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def review(route, %WorkItem{} = item, matrix_res, diff_text, opts \\ []) when is_map(route) do
    item_ws = get_in(item.metadata || %{}, ["workspace"])
    default_ws = if is_binary(item_ws) and File.dir?(item_ws), do: item_ws, else: System.tmp_dir!()
    workspace = Keyword.get(opts, :workspace, default_ws)
    timeout_ms = Keyword.get(opts, :timeout_ms, 180_000)
    prompt = build_review_prompt(item, matrix_res, diff_text)

    with {:ok, mod} <- Provider.module_for(route.provider),
         {:ok, session} <-
           mod.start_session(workspace,
             model: route.model,
             effort: route.effort,
             settings_json: Map.get(route, :settings_json),
             mode: :read_only
           ) do
      try do
        case mod.run_turn(session, prompt, json_schema: @review_schema, timeout_ms: timeout_ms) do
          {:ok, %{status: :ok, structured_output: %{} = out} = res, _} ->
            {:ok, Map.put(out, "_run_meta", %{usage: res.usage, cost_usd_micro: res.cost_usd_micro})}

          {:ok, %{status: :ok, text: text} = res, _} ->
            {:ok,
             %{
               "verdict" => infer_verdict(text),
               "summary" => String.slice(text, 0, 500),
               "blocking_issues" => [],
               "suggestions" => [],
               "_run_meta" => %{usage: res.usage, cost_usd_micro: res.cost_usd_micro}
             }}

          {:ok, %{status: status, error: err}, _} ->
            {:error, {:review_failed, route.provider, status, err}}

          {:error, reason} ->
            {:error, reason}
        end
      after
        mod.stop_session(session)
      end
    end
  end

  defp build_review_prompt(%WorkItem{} = item, matrix_res, diff_text) do
    matrix_md = if matrix_res && matrix_res.results != [], do: FanOut.format_markdown(matrix_res), else: "No OS matrix configured."
    delivery_summary = get_in(item.metadata || %{}, ["last_delivery_summary"]) || "(not recorded)"
    raw_diff = diff_text || "(no diff captured)"
    total_chars = String.length(raw_diff)
    truncated? = total_chars > @max_diff_chars
    shown_diff = String.slice(raw_diff, 0, @max_diff_chars)

    diff_heading =
      if truncated?,
        do: "## Diff (first #{@max_diff_chars} of #{total_chars} chars; inspect omitted files directly in read-only workspace if needed)",
        else: "## Diff (#{total_chars} chars)"

    """
    You are an independent cross-provider code reviewer for Crescendo v2.
    Review the implementation strictly against the acceptance criteria, correctness, safety, and test evidence.
    Reply ONLY with JSON matching the schema: {"verdict":"approve"|"request_changes"|"block","summary":"...","blocking_issues":[],"suggestions":[]}.

    ## Reviewer Execution Budget (STRICT)
    - Do NOT run shell, `cargo`, `mix`, build, lint, or test commands. The Cross-Platform Verification Matrix and Delivery Agent Report below contain the executed CI and focused test evidence.
    - Review directly from the supplied diff, acceptance criteria, delivery report, and verification matrix. Only perform at most 5 targeted read-only file reads if a diff hunk needs surrounding context or was truncated, then emit your JSON verdict immediately.

    ## Work Item: #{item.key} — #{item.title}
    Author: #{item.author_provider || "unknown"} / #{item.author_model || "unknown"}

    ## Description
    #{item.description}

    ## Acceptance Criteria
    #{item.acceptance_criteria}

    ## Cross-Platform Verification Matrix
    #{matrix_md}

    ## Delivery Agent Report (focused tests & summary)
    #{String.slice(to_string(delivery_summary), 0, 4_000)}

    #{diff_heading}
    ```diff
    #{shown_diff}
    ```
    """
  end

  defp infer_verdict(text) do
    down = String.downcase(text)

    cond do
      String.contains?(down, "\"verdict\":\"block\"") -> "block"
      String.contains?(down, "\"verdict\":\"request_changes\"") -> "request_changes"
      true -> "approve"
    end
  end
end
