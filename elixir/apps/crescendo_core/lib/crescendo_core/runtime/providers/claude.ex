defmodule CrescendoCore.Runtime.Providers.Claude do
  @moduledoc """
  Claude Code (`claude`) CLI provider — primary multi-role provider (delivery, Report Cards,
  cross-provider PR reviews, 3-model Council, and escalations) powered by `claude-opus-5-6`.
  """

  @behaviour CrescendoCore.Runtime.Provider

  alias CrescendoCore.Pricing
  alias CrescendoCore.Runtime.{Event, ProcessControl}

  @default_command "claude"
  @default_timeout_ms 1_800_000

  @impl true
  def id, do: :claude

  @impl true
  def start_session(workspace, opts \\ []) do
    command = Keyword.get(opts, :command, @default_command)

    case ProcessControl.resolve_executable(command) do
      nil ->
        {:error, {:executable_not_found, command}}

      exe ->
        session = %{
          provider: :claude,
          command: exe,
          workspace: Path.expand(workspace),
          model: Keyword.get(opts, :model, "claude-opus-5-6"),
          effort: Keyword.get(opts, :effort),
          mode: Keyword.get(opts, :mode, :auto),
          session_id: Keyword.get(opts, :session_id) || Keyword.get(opts, :conversation_id),
          mcp_config: Keyword.get(opts, :mcp_config),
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
    args = build_turn_args(session, prompt, opts)

    emit(on_event, :turn_started, %{
      model: Keyword.get(opts, :model, session.model),
      effort: Keyword.get(opts, :effort, session.effort),
      session_id: session.session_id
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
          result = stream_turn(port, on_event, System.monotonic_time(:millisecond) + timeout_ms, initial_acc())
          updated = %{session | active_port: nil, session_id: result.conversation_id || session.session_id}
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
  def probe_quota(_opts \\ []) do
    # Claude Code CLI reports usage and rate limits inline on stream-json envelopes;
    # Master tracks rolling daily budget and rate-limit cooldowns locally.
    {:ok, []}
  end

  @impl true
  def list_models(_opts \\ []) do
    {:ok,
     [
       %{slug: "claude-opus-5-6", display_name: "Claude Opus 5.6", provider: :claude, pool_id: "claude", family: :claude},
       %{slug: "claude-opus-5-5", display_name: "Claude Opus 5.5", provider: :claude, pool_id: "claude", family: :claude},
       %{slug: "claude-sonnet-5-5", display_name: "Claude Sonnet 5.5", provider: :claude, pool_id: "claude", family: :claude},
       %{slug: "opus", display_name: "Claude Opus (Latest)", provider: :claude, pool_id: "claude", family: :claude},
       %{slug: "sonnet", display_name: "Claude Sonnet (Latest)", provider: :claude, pool_id: "claude", family: :claude}
     ]}
  end

  @impl true
  def health_check(opts \\ []) do
    command = Keyword.get(opts, :command, @default_command)

    case ProcessControl.resolve_executable(command) do
      nil -> {:error, :not_installed}
      path -> {:ok, %{provider: :claude, path: path, available: true}}
    end
  end

  defp build_turn_args(session, prompt, opts) do
    model = Keyword.get(opts, :model, session.model)
    effort = Keyword.get(opts, :effort, session.effort)
    mode = Keyword.get(opts, :mode, session.mode)
    json_schema = Keyword.get(opts, :json_schema)

    ["-p", "--output-format", "stream-json", "--verbose"]
    |> maybe_permission_mode(mode)
    |> maybe_flag("--model", model)
    |> maybe_flag("--effort", effort)
    |> maybe_flag("--resume", session.session_id)
    |> maybe_flag("--json-schema", encode_schema(json_schema))
    |> maybe_mcp(session.mcp_config)
    |> Kernel.++([prompt])
  end

  defp maybe_flag(args, _flag, nil), do: args
  defp maybe_flag(args, _flag, ""), do: args
  defp maybe_flag(args, flag, val), do: args ++ [flag, to_string(val)]

  defp maybe_permission_mode(args, m) when m in [:read_only, :plan], do: args ++ ["--permission-mode", "plan"]
  defp maybe_permission_mode(args, :accept_edits), do: args ++ ["--permission-mode", "acceptEdits"]
  defp maybe_permission_mode(args, _), do: args ++ ["--dangerously-skip-permissions"]

  defp maybe_mcp(args, nil), do: args
  defp maybe_mcp(args, path), do: args ++ ["--strict-mcp-config", "--mcp-config", path]

  defp encode_schema(nil), do: nil
  defp encode_schema(s) when is_binary(s), do: s
  defp encode_schema(m) when is_map(m), do: Jason.encode!(m)

  defp initial_acc do
    %{
      buffer: "",
      text_parts: [],
      session_id: nil,
      usage: %{input_tokens: 0, output_tokens: 0, thinking_tokens: 0, cache_read_tokens: 0, total_tokens: 0},
      cost_usd_micro: 0,
      observed_model: nil,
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
      {:ok, msg} when is_map(msg) -> apply_message(msg, on_event, acc)
      _ -> acc
    end
  end

  defp apply_message(%{"type" => "system", "session_id" => sid} = msg, on_event, acc) do
    emit(on_event, :session_started, %{session_id: sid, model: msg["model"]})
    %{acc | session_id: sid, observed_model: msg["model"] || acc.observed_model}
  end

  defp apply_message(%{"type" => "assistant", "message" => %{"content" => blocks}} = msg, on_event, acc) when is_list(blocks) do
    acc = if msg["session_id"], do: %{acc | session_id: msg["session_id"]}, else: acc

    Enum.reduce(blocks, acc, fn
      %{"type" => "text", "text" => text}, a ->
        emit(on_event, :delta, %{stream: :assistant, text: text})
        %{a | text_parts: [text | a.text_parts]}

      %{"type" => "tool_use", "name" => name} = block, a ->
        emit(on_event, :tool_call, %{call_id: block["id"], name: name, arguments: block["input"]})
        a

      _, a ->
        a
    end)
  end

  defp apply_message(%{"type" => "result"} = msg, on_event, acc) do
    usage = parse_claude_usage(msg["usage"], acc.usage)
    cost_micro = effective_claude_cost(msg["total_cost_usd"], acc, usage)
    is_err = msg["is_error"] == true
    result_text = if is_binary(msg["result"]), do: msg["result"]
    throttled? = record_claude_error_signals(is_err, result_text, on_event)

    %{
      acc
      | session_id: msg["session_id"] || acc.session_id,
        usage: usage,
        cost_usd_micro: cost_micro,
        structured_output: msg["structured_output"] || parse_possible_json(result_text),
        text_parts: maybe_append_result_text(acc.text_parts, result_text),
        rate_limited: acc.rate_limited or throttled?,
        error: if(is_err, do: result_text || :claude_result_error, else: acc.error)
    }
  end

  defp apply_message(_, _on_event, acc), do: acc

  defp effective_claude_cost(total_usd, acc, usage) do
    case parse_cost_micro(total_usd, acc.cost_usd_micro) do
      c when c > 0 -> c
      _ -> Pricing.estimate_micro_usd(acc.observed_model, usage)
    end
  end

  defp record_claude_error_signals(true, text, on_event) do
    msg = text || ""
    rl? = rate_limit_error?(msg)
    auth? = auth_error?(msg)
    if rl?, do: emit(on_event, :rate_limited, %{pool_id: "claude", reason: text})
    if auth?, do: emit(on_event, :error, %{pool_id: "claude", reason: "authentication_failed"})
    rl? or auth?
  end

  defp record_claude_error_signals(false, _text, _on_event), do: false

  defp parse_cost_micro(n, _fallback) when is_number(n), do: round(n * 1_000_000)
  defp parse_cost_micro(_, fallback), do: fallback

  defp parse_claude_usage(%{} = u, _fallback) do
    input = u["input_tokens"] || 0
    output = u["output_tokens"] || 0
    cache = u["cache_read_input_tokens"] || 0
    thinking = get_in(u, ["output_tokens_details", "thinking_tokens"]) || 0

    %{
      input_tokens: input,
      output_tokens: output,
      thinking_tokens: thinking,
      cache_read_tokens: cache,
      total_tokens: input + output
    }
  end

  defp parse_claude_usage(_, fallback), do: fallback

  defp maybe_append_result_text([], text) when is_binary(text), do: [text]
  defp maybe_append_result_text(parts, _text), do: parts

  defp finalize_acc(acc, status) do
    text = acc.text_parts |> Enum.reverse() |> Enum.join("")

    %{
      status: status,
      text: text,
      structured_output: acc.structured_output || parse_possible_json(text),
      conversation_id: acc.session_id,
      usage: acc.usage,
      cost_usd_micro: acc.cost_usd_micro,
      observed_model: acc.observed_model,
      error: acc.error
    }
  end

  defp parse_possible_json(text) when is_binary(text) do
    trimmed = String.trim(text)

    if String.starts_with?(trimmed, "{") or String.starts_with?(trimmed, "[") do
      case Jason.decode(trimmed) do
        {:ok, v} -> v
        _ -> nil
      end
    end
  end

  defp parse_possible_json(_), do: nil

  defp rate_limit_error?(reason) do
    down = String.downcase(reason)

    String.contains?(down, "rate limit") or String.contains?(down, "usage limit") or
      String.contains?(down, "hit your limit") or String.contains?(down, "limit reached") or
      String.contains?(down, "quota") or String.contains?(down, "429") or
      String.contains?(down, "overloaded")
  end

  defp auth_error?(reason) do
    down = String.downcase(reason)

    String.contains?(down, "failed to authenticate") or String.contains?(down, "oauth") or
      String.contains?(down, "authentication_failed") or String.contains?(down, "not logged in") or
      String.contains?(down, "/login") or String.contains?(down, "invalid api key")
  end

  defp emit(on_event, kind, payload) do
    on_event.(Event.new(kind, :claude, payload))
    :ok
  end
end
