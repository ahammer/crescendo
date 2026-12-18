defmodule CrescendoMaster.Triage do
  @moduledoc """
  Autonomous work-item triage and scorecarding pipeline.

  1. Runs a fast read-only `agy` (`gemini-helium-medium`) structured classification
     with `--json-schema` to assess `complexity`, `risk`, `platform`, `required_capabilities`,
     `impact`, `confidence`, `effort`, `alignment`, `ambiguous`, and `rationale`.
  2. When `Council.should_convene?/1` triggers (`complex`, `exceptional`, `high` risk, or
     `ambiguous`), automatically escalates to the selective 3-model Council
     (`agy:gemini` + `agy:3p` Claude + `codex` -> `agy` Chair) for a grounded consensus!
  3. Persists the classification and `Scorecard` to SQLite (auto-promoting qualifying `inbox` items).
  """

  alias CrescendoCore.Runtime.Provider
  alias CrescendoMaster.{Board, Council}
  alias CrescendoMaster.Schema.WorkItem

  @hardware_capabilities ~w(gpu vulkan metal xcode msvc dx12 docker)

  @triage_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => [
      "complexity",
      "risk",
      "platform",
      "required_capabilities",
      "impact",
      "confidence",
      "effort",
      "alignment",
      "ambiguous",
      "rationale"
    ],
    "properties" => %{
      "complexity" => %{"type" => "string", "enum" => ~w(routine standard complex exceptional)},
      "risk" => %{"type" => "string", "enum" => ~w(low normal high)},
      "platform" => %{"type" => "string", "enum" => ~w(any linux macos windows)},
      "required_capabilities" => %{
        "type" => "array",
        "items" => %{"type" => "string", "enum" => @hardware_capabilities}
      },
      "impact" => %{"type" => "integer", "minimum" => 1, "maximum" => 5},
      "confidence" => %{"type" => "integer", "minimum" => 1, "maximum" => 5},
      "effort" => %{"type" => "integer", "minimum" => 1, "maximum" => 5},
      "alignment" => %{"type" => "integer", "minimum" => 1, "maximum" => 5},
      "ambiguous" => %{"type" => "boolean"},
      "rationale" => %{"type" => "string"}
    }
  }

  @doc "Returns the strict JSON schema used for structured triage."
  @spec schema() :: map()
  def schema, do: @triage_schema

  @doc "Triages an untriaged `WorkItem`, optionally escalating to the 3-model Council, and records its Scorecard."
  @spec triage_item(WorkItem.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def triage_item(%WorkItem{} = item, opts \\ []) do
    prompt = build_triage_prompt(item)
    runner = Keyword.get(opts, :triage_runner, &default_triage_runner/2)

    with {:ok, initial} <- runner.(prompt, opts) do
      {final_decision, origin, council_res} =
        if Council.should_convene?(initial) and Keyword.get(opts, :enable_council, true) do
          convene_triage_council(item, prompt, initial, opts)
        else
          {initial, "triage", nil}
        end

      platform = if item.platform == "any", do: final_decision["platform"] || "any", else: item.platform

      suggested_caps =
        final_decision["required_capabilities"]
        |> List.wrap()
        |> Enum.map(&String.downcase(to_string(&1)))
        |> Enum.filter(&(&1 in @hardware_capabilities))

      caps = Enum.uniq((item.required_capabilities || []) ++ suggested_caps)

      {:ok, updated_item} =
        Board.update_work_item(item, %{
          complexity: valid_in(final_decision["complexity"], ~w(routine standard complex exceptional), "standard"),
          risk: valid_in(final_decision["risk"], ~w(low normal high), "normal"),
          platform: valid_in(platform, ~w(any linux macos windows), "any"),
          required_capabilities: caps
        })

      {:ok, card_res} =
        Board.record_scorecard(updated_item, %{
          origin: origin,
          impact: clamp_1_5(final_decision["impact"]),
          confidence: clamp_1_5(final_decision["confidence"]),
          effort: clamp_1_5(final_decision["effort"]),
          alignment: clamp_1_5(final_decision["alignment"]),
          rationale: to_string(final_decision["rationale"] || ""),
          evidence_refs: [item.key]
        })

      _ =
        Board.append_workpad(
          card_res.work_item,
          "Triaged (#{origin}): complexity=#{updated_item.complexity} risk=#{updated_item.risk} score=#{card_res.scorecard.composite_score} (#{final_decision["rationale"]})"
        )

      {:ok, %{work_item: card_res.work_item, scorecard: card_res.scorecard, promoted: card_res.promoted, council: council_res}}
    end
  end

  defp convene_triage_council(item, prompt, initial, opts) do
    council_opts =
      [
        work_item_id: item.id,
        project_id: item.project_id,
        topic: "triage",
        trigger_reason: "selective_triage",
        json_schema: @triage_schema,
        timeout_ms: Keyword.get(opts, :timeout_ms, 120_000)
      ]
      |> maybe_put_opt(:runner, Keyword.get(opts, :council_runner))

    case Council.convene(prompt, council_opts) do
      {:ok, res} when is_map(res.decision) and map_size(res.decision) > 0 ->
        {Map.merge(initial, res.decision), "council", res}

      _ ->
        {initial, "triage", nil}
    end
  end

  defp default_triage_runner(prompt, opts) do
    workspace = Keyword.get(opts, :workspace, System.tmp_dir!())
    model = Keyword.get(opts, :model, "gemini-helium-medium")
    settings_json = Keyword.get(opts, :settings_json)

    with {:ok, mod} <- Provider.module_for(:agy),
         {:ok, session} <- mod.start_session(workspace, model: model, settings_json: settings_json, mode: :read_only) do
      try do
        case mod.run_turn(session, prompt, json_schema: @triage_schema, timeout_ms: Keyword.get(opts, :timeout_ms, 60_000)) do
          {:ok, %{status: :ok, structured_output: %{} = out}, _} -> {:ok, out}
          {:ok, %{status: status, error: err}, _} -> {:error, {:triage_failed, status, err}}
          {:error, reason} -> {:error, reason}
        end
      after
        mod.stop_session(session)
      end
    end
  end

  defp build_triage_prompt(%WorkItem{} = item) do
    """
    You are the Crescendo v2 Triage & Scorecarding Classifier.
    Classify this work item accurately and return ONLY JSON matching the schema.

    Work Item: #{item.key} (project: #{item.project_id})
    Title: #{item.title}
    Requested Platform: #{item.platform}
    Description:
    #{item.description}

    Acceptance Criteria:
    #{item.acceptance_criteria}

    Scoring guidance (1=lowest, 5=highest):
    - complexity: routine (small bounded edit/test), standard (normal feature/fix), complex (multi-module/concurrency/protocol), exceptional (novel architecture)
    - risk: low (isolated tests/docs), normal (app logic), high (security/auth/data-loss/production cutover)
    - required_capabilities: ONLY physical/OS-toolchain capabilities from #{inspect(@hardware_capabilities)} if strictly required (e.g. GPU shaders, Xcode, MSVC). Leave empty [] for ordinary code/web/CLI/test work!
    - ambiguous: true only if acceptance criteria are genuinely unclear or conflicting.
    """
  end

  defp valid_in(val, allowed, fallback), do: if(to_string(val) in allowed, do: to_string(val), else: fallback)
  defp clamp_1_5(n) when is_integer(n), do: min(max(n, 1), 5)
  defp clamp_1_5(n) when is_float(n), do: n |> round() |> clamp_1_5()
  defp clamp_1_5(_), do: 3
  defp maybe_put_opt(opts, _k, nil), do: opts
  defp maybe_put_opt(opts, k, v), do: Keyword.put(opts, k, v)
end
