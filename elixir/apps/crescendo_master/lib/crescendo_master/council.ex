defmodule CrescendoMaster.Council do
  @moduledoc """
  Selective 3-model Council (`agy` + `claude` + `codex` -> `agy` Chair) for:
  - Complex / high-risk / ambiguous issue triage & scorecarding
  - Architecture RFCs & on-demand chat consultations (`crescendo_council_ask`)
  - Daily retrospectives

  Tolerates secondary provider rate limits or failures gracefully via `min_quorum`,
  persists full ballot provenance to SQLite, and renders compact GitHub scorecard comments.
  """

  alias CrescendoCore.Runtime.Provider
  alias CrescendoMaster.Board

  @default_gemini_settings %{
    "orchestrator" => %{"planner" => "gemini-4-neon-xhigh", "executor" => "gemini-helium-high"}
  }

  @default_panelists [
    %{provider: :agy, model: "gemini-pro-orchestrator-neon", effort: "high", settings_json: @default_gemini_settings},
    %{provider: :agy, model: "claude-opus-5-5-medium", effort: "medium"},
    %{provider: :codex, model: "gpt-6.2-sol", effort: "high"}
  ]

  @default_chair %{provider: :agy, model: "gemini-pro-orchestrator-neon", effort: "high", settings_json: @default_gemini_settings}

  @doc "Decides whether an incoming work item warrants a selective 3-model Council vs. fast single-model AGY triage."
  @spec should_convene?(map()) :: boolean()
  def should_convene?(item_or_triage) when is_map(item_or_triage) do
    complexity = to_string(item_or_triage[:complexity] || item_or_triage["complexity"] || "")
    risk = to_string(item_or_triage[:risk] || item_or_triage["risk"] || "")
    ambiguous? = item_or_triage[:ambiguous] == true or item_or_triage["ambiguous"] == true
    topic = to_string(item_or_triage[:topic] || item_or_triage["topic"] || "")

    complexity in ["complex", "exceptional"] or risk == "high" or ambiguous? or topic in ["architecture", "retrospective"]
  end

  @doc """
  Convenes the Council in parallel, synthesizes via Chair, and persists results to SQLite (when `:persist` is true).

  Options:
  - `:panelists` — list of `%{provider, model, effort}`
  - `:chair` — `%{provider, model, effort}`
  - `:min_quorum` — minimum succeeding panelists (default `2`, gracefully degrades to `1` if `allow_single_fallback: true`)
  - `:json_schema` — optional JSON schema enforced on panelist & chair responses
  - `:workspace` — working directory for read-only runs (default `System.tmp_dir!()`)
  - `:runner` — injectable `(panelist, prompt, opts) -> {:ok, map()} | {:error, term()}` for testing or remote dispatch
  - `:persist` — persist session & ballots to SQLite (default `true`)
  - `:work_item_id`, `:project_id`, `:topic`, `:trigger_reason`
  """
  @spec convene(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def convene(prompt, opts \\ []) when is_binary(prompt) do
    panelists = Keyword.get(opts, :panelists, @default_panelists)
    chair = Keyword.get(opts, :chair, @default_chair)
    min_quorum = Keyword.get(opts, :min_quorum, 2)
    allow_single = Keyword.get(opts, :allow_single_fallback, true)
    runner = Keyword.get(opts, :runner, &default_panelist_runner/3)
    timeout_ms = Keyword.get(opts, :timeout_ms, 180_000)

    ballots =
      panelists
      |> Task.async_stream(
        fn panelist -> run_one_panelist(panelist, prompt, opts, runner) end,
        max_concurrency: length(panelists),
        timeout: timeout_ms,
        on_timeout: :kill_task
      )
      |> Enum.zip(panelists)
      |> Enum.map(fn
        {{:ok, ballot}, _p} ->
          ballot

        {{:exit, reason}, p} ->
          %{
            provider: Atom.to_string(p.provider),
            model: p.model,
            status: "error",
            opinion: %{},
            duration_ms: timeout_ms,
            error_reason: "task_exit: #{inspect(reason)}"
          }
      end)

    succeeded = Enum.filter(ballots, &(&1.status == "ok"))
    required = if allow_single, do: min(min_quorum, 1), else: min_quorum

    if length(succeeded) < required do
      {:error, {:quorum_not_met, length(succeeded), min_quorum, ballots}}
    else
      quorum_status =
        cond do
          length(succeeded) == length(panelists) -> "full"
          length(succeeded) >= min_quorum -> "partial"
          true -> "degraded_single"
        end

      {decision, disagreement} = synthesize_with_chair(chair, prompt, succeeded, opts, runner)

      session_attrs = %{
        work_item_id: Keyword.get(opts, :work_item_id),
        project_id: Keyword.get(opts, :project_id),
        topic: Keyword.get(opts, :topic, "triage"),
        trigger_reason: Keyword.get(opts, :trigger_reason, "selective"),
        quorum_status: quorum_status,
        chair_provider: Atom.to_string(chair.provider),
        chair_model: chair.model,
        decision: decision,
        disagreement_summary: disagreement
      }

      persisted =
        if Keyword.get(opts, :persist, true) do
          case Board.record_council_session(session_attrs, ballots) do
            {:ok, record} -> record
            _ -> nil
          end
        end

      {:ok,
       %{
         session_id: persisted && persisted.id,
         quorum_status: quorum_status,
         chair: chair,
         decision: decision,
         disagreement_summary: disagreement,
         ballots: ballots
       }}
    end
  end

  @doc "Formats a compact markdown scorecard comment suitable for posting on a GitHub PR."
  @spec format_markdown_summary(map()) :: String.t()
  def format_markdown_summary(%{quorum_status: quorum, ballots: ballots, decision: decision} = result) do
    rows =
      Enum.map_join(ballots, "\n", fn b ->
        verdict = b.opinion["verdict"] || b.opinion["complexity"] || b.status
        summary = b.opinion["summary"] || b.opinion["rationale"] || b.error_reason || "-"
        "| `#{b.provider}` | `#{b.model}` | #{b.status} | #{verdict} | #{String.slice(to_string(summary), 0, 120)} |"
      end)

    disagreement = Map.get(result, :disagreement_summary, "")

    """
    ### Crescendo Council Scorecard (`quorum: #{quorum}`)

    | Provider | Model | Status | Signal | Summary |
    | --- | --- | --- | --- | --- |
    #{rows}

    **Synthesized Decision:** `#{Jason.encode!(decision)}`
    #{if disagreement != "", do: "\n**Disagreements:** #{disagreement}\n", else: ""}
    """
    |> String.trim()
  end

  defp run_one_panelist(panelist, prompt, opts, runner) do
    t0 = System.monotonic_time(:millisecond)

    case runner.(panelist, prompt, opts) do
      {:ok, %{status: :ok} = res} ->
        opinion = res[:structured_output] || %{"summary" => res[:text] || ""}

        %{
          provider: Atom.to_string(panelist.provider),
          model: panelist.model,
          status: "ok",
          opinion: if(is_map(opinion), do: opinion, else: %{"value" => opinion}),
          duration_ms: System.monotonic_time(:millisecond) - t0,
          error_reason: nil
        }

      {:ok, %{status: status, error: err}} ->
        %{
          provider: Atom.to_string(panelist.provider),
          model: panelist.model,
          status: Atom.to_string(status),
          opinion: %{},
          duration_ms: System.monotonic_time(:millisecond) - t0,
          error_reason: inspect(err)
        }

      {:error, reason} ->
        %{
          provider: Atom.to_string(panelist.provider),
          model: panelist.model,
          status: "error",
          opinion: %{},
          duration_ms: System.monotonic_time(:millisecond) - t0,
          error_reason: inspect(reason)
        }
    end
  end

  defp synthesize_with_chair(_chair, _prompt, [single], _opts, _runner) do
    {single.opinion, "single-panelist fallback"}
  end

  defp synthesize_with_chair(chair, original_prompt, succeeded, opts, runner) do
    opinions_json =
      succeeded
      |> Enum.map(&%{provider: &1.provider, model: &1.model, opinion: &1.opinion})
      |> Jason.encode!(pretty: true)

    chair_prompt = """
    You are the Chair of the Crescendo Multi-Model Council.
    Synthesize the panelist opinions below into a single canonical JSON object matching the task schema,
    and include a `"disagreement_summary"` field noting any substantive disagreements.

    ## Original Question / Task
    #{original_prompt}

    ## Panelist Opinions
    #{opinions_json}
    """

    case runner.(chair, chair_prompt, opts) do
      {:ok, %{status: :ok, structured_output: %{} = out}} ->
        {Map.delete(out, "disagreement_summary"), to_string(out["disagreement_summary"] || "")}

      {:ok, %{status: :ok, text: text}} ->
        {%{"summary" => text}, ""}

      _ ->
        {hd(succeeded).opinion, "chair_fallback_to_first_panelist"}
    end
  end

  defp default_panelist_runner(panelist, prompt, opts) do
    workspace = Keyword.get(opts, :workspace, System.tmp_dir!())
    json_schema = Keyword.get(opts, :json_schema)

    with {:ok, mod} <- Provider.module_for(panelist.provider),
         {:ok, session} <-
           mod.start_session(workspace,
             model: panelist.model,
             effort: panelist[:effort],
             settings_json: panelist[:settings_json],
             mode: :read_only
           ) do
      try do
        case mod.run_turn(session, prompt, json_schema: json_schema, timeout_ms: Keyword.get(opts, :timeout_ms, 120_000)) do
          {:ok, result, _updated} -> {:ok, result}
          {:error, reason} -> {:error, reason}
        end
      after
        mod.stop_session(session)
      end
    end
  end
end
