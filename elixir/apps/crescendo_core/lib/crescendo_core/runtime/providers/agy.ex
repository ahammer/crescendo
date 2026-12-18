defmodule CrescendoCore.Runtime.Providers.Agy do
  @moduledoc """
  Antigravity (`agy`) CLI provider — Crescendo v2's primary $200 workhorse.

  Executes turns non-interactively via:
    `agy --output-format stream-json --dangerously-skip-permissions --model <model> [--mode plan] [--json-schema <schema>] [--settings <json>] --print <prompt>`
  and parses the real NDJSON stream (`init`, `step_update`, `result` including `structured_output`).
  Omits standalone `--effort` for models with an effort suffix or Orchestrator slugs (configured via `--settings`).
  Probes both `agy:gemini` and `agy:3p` quota pools via `agy usage --json`.
  """

  @behaviour CrescendoCore.Runtime.Provider

  alias CrescendoCore.Pricing
  alias CrescendoCore.Quota.PoolSnapshot
  alias CrescendoCore.Runtime.{Event, ProcessControl}

  @default_command "agy"
  @default_timeout_ms 1_800_000

  @impl true
  def id, do: :agy

  @impl true
  def start_session(workspace, opts \\ []) do
    command = Keyword.get(opts, :command, @default_command)

    case ProcessControl.resolve_executable(command) do
      nil ->
        {:error, {:executable_not_found, command}}

      exe ->
        session = %{
          provider: :agy,
          command: exe,
          workspace: Path.expand(workspace),
          model: Keyword.get(opts, :model, "gemini-4-neon-high"),
          effort: Keyword.get(opts, :effort),
          mode: Keyword.get(opts, :mode, :auto),
          conversation_id: Keyword.get(opts, :conversation_id),
          settings_json: Keyword.get(opts, :settings_json),
          env: Keyword.get(opts, :env, %{}),
          active_port: nil
        }

        {:ok, session}
    end
  end

  @impl true
  def run_turn(session, prompt, opts \\ []) when is_binary(prompt) do
    on_event = Keyword.get(opts, :on_event, fn _ -> :ok end)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    model = Keyword.get(opts, :model, session.model)
    args = build_turn_args(session, prompt, opts)

    emit(on_event, :turn_started, %{
      model: model,
      effort: Keyword.get(opts, :effort, session.effort),
      conversation_id: session.conversation_id
    })

    case ProcessControl.open_port(session.command, args,
           cd: session.workspace,
           env: session.env,
           stderr_to_stdout: true,
           stdin: :null
         ) do
      {:ok, port} ->
        session = %{session | active_port: port}

        try do
          result = stream_turn(port, on_event, System.monotonic_time(:millisecond) + timeout_ms, initial_acc(model))
          updated = %{session | active_port: nil, conversation_id: result.conversation_id || session.conversation_id}
          emit(on_event, :turn_completed, result)
          {:ok, result, updated}
        after
          ProcessControl.stop(port)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def cancel_turn(%{active_port: port}) when is_port(port), do: ProcessControl.stop(port)
  def cancel_turn(_session), do: :ok

  @impl true
  def stop_session(session), do: cancel_turn(session)

  @impl true
  def probe_quota(opts \\ []) do
    command = Keyword.get(opts, :command, @default_command)
    timeout_ms = Keyword.get(opts, :timeout_ms, 20_000)

    case ProcessControl.run(command, ["usage", "--json"], timeout_ms: timeout_ms, stderr_to_stdout: false) do
      {:ok, {output, 0}} ->
        PoolSnapshot.normalize_agy_json(extract_json_line(output), DateTime.utc_now())

      {:ok, {output, status}} ->
        {:error, {:agy_usage_failed, status, String.slice(output, 0, 400)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def list_models(opts \\ []) do
    command = Keyword.get(opts, :command, @default_command)
    timeout_ms = Keyword.get(opts, :timeout_ms, 20_000)

    case ProcessControl.run(command, ["models"], timeout_ms: timeout_ms, stderr_to_stdout: true) do
      {:ok, {output, 0}} ->
        {:ok, parse_models_output(output)}

      {:ok, {output, status}} ->
        {:error, {:agy_models_failed, status, String.slice(output, 0, 400)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def health_check(opts \\ []) do
    command = Keyword.get(opts, :command, @default_command)

    case ProcessControl.resolve_executable(command) do
      nil -> {:error, :not_installed}
      path -> {:ok, %{provider: :agy, path: path, available: true}}
    end
  end

  @doc "Parses `agy models` stdout into structured catalog entries."
  @spec parse_models_output(String.t()) :: [map()]
  def parse_models_output(output) when is_binary(output) do
    output
    |> String.split(~r/\r?\n/, trim: true)
    |> Enum.map(&strip_ansi/1)
    |> Enum.flat_map(&parse_model_line/1)
  end

  defp parse_model_line(line) do
    case Regex.run(~r/^\s*([a-z0-9][a-z0-9._-]+)\s{2,}(.+?)\s*$/, line) do
      [_, slug, display] ->
        [%{slug: slug, display_name: display, provider: :agy, pool_id: infer_pool_id(slug), family: infer_family(slug)}]

      _ ->
        []
    end
  end

  defp infer_pool_id(slug) do
    cond do
      String.starts_with?(slug, "gemini") -> "agy:gemini"
      String.starts_with?(slug, "claude") or String.starts_with?(slug, "gpt") -> "agy:3p"
      true -> "agy:gemini"
    end
  end

  defp infer_family(slug) do
    cond do
      String.starts_with?(slug, "claude") -> :claude
      String.starts_with?(slug, "gpt") -> :openai
      true -> :gemini
    end
  end

  defp build_turn_args(session, prompt, opts) do
    model = Keyword.get(opts, :model, session.model)
    effort = Keyword.get(opts, :effort, session.effort)
    mode = Keyword.get(opts, :mode, session.mode)
    json_schema = Keyword.get(opts, :json_schema)
    settings_json = Keyword.get(opts, :settings_json, session.settings_json)

    ["--output-format", "stream-json", "--dangerously-skip-permissions"]
    |> maybe_flag("--model", model)
    |> maybe_effort_flag(model, effort)
    |> maybe_mode_flag(mode)
    |> maybe_flag("--conversation", session.conversation_id)
    |> maybe_flag("--json-schema", encode_schema(json_schema))
    |> maybe_flag("--settings", encode_schema(settings_json))
    |> Kernel.++(["--print", prompt])
  end

  defp maybe_effort_flag(args, _model, nil), do: args
  defp maybe_effort_flag(args, _model, ""), do: args

  defp maybe_effort_flag(args, model, effort) do
    if is_binary(model) and (Regex.match?(~r/-(low|medium|high|xhigh|max)$/, model) or orchestrator_model?(model)) do
      args
    else
      args ++ ["--effort", to_string(effort)]
    end
  end

  defp orchestrator_model?(model) do
    model |> String.downcase() |> String.contains?("orchestrator")
  end

  defp maybe_flag(args, _flag, nil), do: args
  defp maybe_flag(args, _flag, ""), do: args
  defp maybe_flag(args, flag, value), do: args ++ [flag, to_string(value)]

  defp maybe_mode_flag(args, m) when m in [:read_only, :plan], do: args ++ ["--mode", "plan"]
  defp maybe_mode_flag(args, :auto), do: args ++ ["--mode", "auto"]
  defp maybe_mode_flag(args, :accept_edits), do: args ++ ["--mode", "accept-edits"]
  defp maybe_mode_flag(args, _), do: args

  defp encode_schema(nil), do: nil
  defp encode_schema(str) when is_binary(str), do: str
  defp encode_schema(map) when is_map(map), do: Jason.encode!(map)

  defp initial_acc(model) do
    %{
      buffer: "",
      text_parts: [],
      final_response: nil,
      conversation_id: nil,
      usage: %{input_tokens: 0, output_tokens: 0, thinking_tokens: 0, cache_read_tokens: 0, total_tokens: 0},
      observed_model: model,
      structured_output: nil,
      rate_limited: false,
      error: nil
    }
  end

  defp stream_turn(port, on_event, deadline, acc) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      finalize_acc(%{acc | error: :timeout}, :timeout)
    else
      receive do
        {^port, {:data, {:noeol, chunk}}} ->
          stream_turn(port, on_event, deadline, %{acc | buffer: acc.buffer <> chunk})

        {^port, {:data, {:eol, chunk}}} ->
          line = acc.buffer <> chunk
          next = handle_ndjson_line(line, on_event, %{acc | buffer: ""})
          stream_turn(port, on_event, deadline, next)

        {^port, {:exit_status, 0}} ->
          status = if acc.rate_limited, do: :rate_limited, else: :ok
          finalize_acc(acc, status)

        {^port, {:exit_status, code}} ->
          status = if acc.rate_limited, do: :rate_limited, else: :error
          finalize_acc(%{acc | error: acc.error || {:exit_status, code}}, status)
      after
        remaining -> finalize_acc(%{acc | error: :timeout}, :timeout)
      end
    end
  end

  defp handle_ndjson_line("", _on_event, acc), do: acc

  defp handle_ndjson_line(line, on_event, acc) do
    case Jason.decode(line) do
      {:ok, msg} when is_map(msg) -> apply_stream_message(msg, on_event, acc)
      _ -> acc
    end
  end

  defp apply_stream_message(msg, on_event, acc) do
    acc = maybe_capture_meta(acc, msg)
    dispatch_stream_message(msg, on_event, acc)
  end

  # Real `agy --output-format stream-json` v2 event envelopes
  defp dispatch_stream_message(%{"event" => "init", "init" => init} = msg, on_event, acc) when is_map(init) do
    cid = msg["conversation_id"] || acc.conversation_id
    model = init["model"] || acc.observed_model
    emit(on_event, :session_started, %{session_id: cid, model: model})
    %{acc | conversation_id: cid, observed_model: model}
  end

  defp dispatch_stream_message(%{"event" => "step_update", "step_update" => step}, on_event, acc) when is_map(step) do
    acc = if is_map(step["usage"]), do: %{acc | usage: normalize_usage(step["usage"])}, else: acc
    apply_step_update(step, on_event, acc)
  end

  defp dispatch_stream_message(%{"event" => "result", "result" => res}, on_event, acc) when is_map(res) do
    acc = if is_binary(res["conversation_id"]), do: %{acc | conversation_id: res["conversation_id"]}, else: acc
    acc = if is_map(res["usage"]), do: %{acc | usage: normalize_usage(res["usage"])}, else: acc

    if res["status"] == "ERROR" do
      record_agy_error(res, on_event, acc)
    else
      resp = res["response"]
      structured = res["structured_output"] || parse_possible_json(resp)
      %{acc | final_response: resp || acc.final_response, structured_output: structured || acc.structured_output}
    end
  end

  # Flat / mock payload compatibility
  defp dispatch_stream_message(%{"response" => resp}, on_event, acc) when is_binary(resp) do
    emit(on_event, :delta, %{stream: :assistant, text: resp})
    %{acc | final_response: resp, text_parts: [resp | acc.text_parts], structured_output: parse_possible_json(resp)}
  end

  defp dispatch_stream_message(%{"type" => type} = msg, on_event, acc) when type in ["thinking", "reasoning"] do
    if chunk = msg["text"] || msg["content"], do: emit(on_event, :delta, %{stream: :reasoning, text: chunk})
    acc
  end

  defp dispatch_stream_message(%{"type" => "error"} = msg, on_event, acc), do: record_agy_error(msg, on_event, acc)
  defp dispatch_stream_message(%{"status" => "ERROR"} = msg, on_event, acc), do: record_agy_error(msg, on_event, acc)
  defp dispatch_stream_message(_, _on_event, acc), do: acc

  defp apply_step_update(%{"text_delta" => delta}, on_event, acc) when is_binary(delta) and delta != "" do
    emit(on_event, :delta, %{stream: :assistant, text: delta})
    %{acc | text_parts: [delta | acc.text_parts]}
  end

  defp apply_step_update(%{"thinking_delta" => delta}, on_event, acc) when is_binary(delta) and delta != "" do
    emit(on_event, :delta, %{stream: :reasoning, text: delta})
    acc
  end

  defp apply_step_update(%{"step_type" => "tool_call", "tool_name" => name} = step, on_event, acc) do
    emit(on_event, :tool_call, %{name: name, arguments: step["arguments"]})
    acc
  end

  defp apply_step_update(%{"step_type" => st, "state" => state} = step, on_event, acc)
       when is_binary(st) and st not in ["user_input", "agent_response"] do
    emit(on_event, :tool_result, %{
      step_type: st,
      state: state,
      step_index: step["step_index"],
      duration_seconds: step["duration_seconds"]
    })

    acc
  end

  defp apply_step_update(_, _on_event, acc), do: acc

  defp record_agy_error(msg, on_event, acc) do
    reason = msg["error"] || msg["message"] || "agy_error"
    rl? = rate_limit_error?(reason)
    if rl?, do: emit(on_event, :rate_limited, %{pool_id: "agy:gemini", reason: to_string(reason)})
    %{acc | error: reason, rate_limited: acc.rate_limited or rl?}
  end

  defp maybe_capture_meta(acc, msg) do
    acc =
      if is_binary(msg["conversation_id"]) and msg["conversation_id"] != "", do: %{acc | conversation_id: msg["conversation_id"]}, else: acc

    acc = if is_binary(msg["model"]), do: %{acc | observed_model: msg["model"]}, else: acc

    case msg["usage"] do
      %{} = u -> %{acc | usage: normalize_usage(u)}
      _ -> acc
    end
  end

  defp normalize_usage(u) do
    %{
      input_tokens: u["input_tokens"] || 0,
      output_tokens: u["output_tokens"] || 0,
      thinking_tokens: u["thinking_tokens"] || 0,
      cache_read_tokens: u["cache_read_tokens"] || 0,
      total_tokens: u["total_tokens"] || (u["input_tokens"] || 0) + (u["output_tokens"] || 0)
    }
  end

  defp finalize_acc(acc, status) do
    text = acc.final_response || acc.text_parts |> Enum.reverse() |> Enum.join("")

    %{
      status: status,
      text: text,
      structured_output: acc.structured_output || parse_possible_json(text),
      conversation_id: acc.conversation_id,
      usage: acc.usage,
      cost_usd_micro: Pricing.estimate_micro_usd(acc.observed_model, acc.usage),
      observed_model: acc.observed_model,
      error: acc.error
    }
  end

  defp parse_possible_json(text) when is_binary(text) do
    trimmed = String.trim(text)

    if String.starts_with?(trimmed, "{") or String.starts_with?(trimmed, "[") do
      case Jason.decode(trimmed) do
        {:ok, val} -> val
        _ -> nil
      end
    end
  end

  defp parse_possible_json(_), do: nil

  defp extract_json_line(output) do
    output
    |> String.split(~r/\r?\n/, trim: true)
    |> Enum.reverse()
    |> Enum.find("", &String.starts_with?(String.trim(&1), "{"))
  end

  defp strip_ansi(str) do
    str |> String.replace(~r/\e\[[0-9;]*[a-zA-Z]/, "") |> String.replace(~r/^.*\r/, "")
  end

  defp rate_limit_error?(reason) do
    down = reason |> to_string() |> String.downcase()
    String.contains?(down, "rate limit") or String.contains?(down, "quota") or String.contains?(down, "429")
  end

  defp emit(on_event, kind, payload) do
    on_event.(Event.new(kind, :agy, payload))
    :ok
  end
end
