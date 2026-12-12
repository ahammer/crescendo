defmodule CrescendoCore.Runtime.Providers.Codex do
  @moduledoc """
  Codex (`codex`) CLI provider — reserved $20 secondary provider for
  cross-provider PR reviews, selective 3-model Council opinions, and stuck-retry escalations.

  Runs non-interactive turns via `codex exec --json` (and probes account quota
  via `codex app-server` `account/rateLimits/read`).
  """

  @behaviour CrescendoCore.Runtime.Provider

  alias CrescendoCore.Pricing
  alias CrescendoCore.Quota.PoolSnapshot
  alias CrescendoCore.Runtime.{Event, ProcessControl}

  @default_command "codex"
  @default_timeout_ms 1_800_000

  @impl true
  def id, do: :codex

  @impl true
  def start_session(workspace, opts \\ []) do
    command = Keyword.get(opts, :command, @default_command)

    case ProcessControl.resolve_executable(command) do
      nil ->
        {:error, {:executable_not_found, command}}

      exe ->
        {:ok,
         %{
           provider: :codex,
           command: exe,
           workspace: Path.expand(workspace),
           model: Keyword.get(opts, :model, "gpt-6.2-sol"),
           effort: Keyword.get(opts, :effort, "high"),
           mode: Keyword.get(opts, :mode, :auto),
           thread_id: Keyword.get(opts, :thread_id),
           env: Keyword.get(opts, :env, %{}),
           active_port: nil
         }}
    end
  end

  @impl true
  def run_turn(session, prompt, opts \\ []) when is_binary(prompt) do
    on_event = Keyword.get(opts, :on_event, fn _ -> :ok end)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    schema_path = maybe_write_schema_file(Keyword.get(opts, :json_schema))
    args = build_exec_args(session, prompt, Keyword.put(opts, :schema_path, schema_path))

    emit(on_event, :turn_started, %{
      model: Keyword.get(opts, :model, session.model),
      effort: Keyword.get(opts, :effort, session.effort)
    })

    try do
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
            updated = %{session | active_port: nil, thread_id: result.conversation_id || session.thread_id}
            emit(on_event, :turn_completed, result)
            {:ok, result, updated}
          after
            ProcessControl.stop(port)
          end

        {:error, reason} ->
          {:error, reason}
      end
    after
      if is_binary(schema_path), do: File.rm(schema_path)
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

    case ProcessControl.open_port(command, ["app-server"], stderr_to_stdout: false) do
      {:ok, port} ->
        try do
          Enum.each(
            [
              %{id: 1, method: "initialize", params: %{clientInfo: %{name: "crescendo-v2-quota", version: "2"}}},
              %{method: "initialized"},
              %{id: 2, method: "account/rateLimits/read"}
            ],
            &Port.command(port, [Jason.encode!(&1), "\n"])
          )

          await_quota(port, System.monotonic_time(:millisecond) + timeout_ms, "")
        after
          ProcessControl.stop(port)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def list_models(_opts \\ []) do
    {:ok,
     [
       %{slug: "gpt-6-luna", display_name: "GPT-6 Luna", provider: :codex, pool_id: "codex", family: :openai},
       %{slug: "gpt-6.1-terra", display_name: "GPT-6.1 Terra", provider: :codex, pool_id: "codex", family: :openai},
       %{slug: "gpt-6.2-sol", display_name: "GPT-6.2 Sol", provider: :codex, pool_id: "codex", family: :openai},
       %{slug: "gpt-6.3-astra", display_name: "GPT-6.3 Astra", provider: :codex, pool_id: "codex", family: :openai},
       %{slug: "gpt-6-astra", display_name: "GPT-6 Astra", provider: :codex, pool_id: "codex", family: :openai}
     ]}
  end

  @impl true
  def health_check(opts \\ []) do
    command = Keyword.get(opts, :command, @default_command)

    case ProcessControl.resolve_executable(command) do
      nil -> {:error, :not_installed}
      path -> {:ok, %{provider: :codex, path: path, available: true}}
    end
  end

  defp build_exec_args(session, prompt, opts) do
    model = Keyword.get(opts, :model, session.model)
    effort = Keyword.get(opts, :effort, session.effort)
    mode = Keyword.get(opts, :mode, session.mode)
    schema_path = Keyword.get(opts, :schema_path)

    sandbox =
      case mode do
        m when m in [:read_only, :plan] -> "read-only"
        _ -> "workspace-write"
      end

    base = ["exec", "--json", "--skip-git-repo-check", "--ephemeral", "-s", sandbox, "-C", session.workspace]
    base = if model, do: base ++ ["-m", to_string(model)], else: base
    base = if effort, do: base ++ ["-c", "model_reasoning_effort=#{effort}"], else: base
    base = if is_binary(schema_path), do: base ++ ["--output-schema", schema_path], else: base
    base ++ [prompt]
  end

  defp maybe_write_schema_file(schema) when is_map(schema) do
    path = Path.join(System.tmp_dir!(), "crescendo_codex_schema_#{System.unique_integer([:positive])}.json")
    File.write!(path, Jason.encode!(schema))
    path
  end

  defp maybe_write_schema_file(_), do: nil

  defp initial_acc do
    %{
      buffer: "",
      text_parts: [],
      final_answer: nil,
      thread_id: nil,
      usage: %{input_tokens: 0, output_tokens: 0, thinking_tokens: 0, cache_read_tokens: 0, total_tokens: 0},
      observed_model: nil,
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

  defp apply_message(%{"type" => "thread.started", "thread_id" => tid}, on_event, acc) do
    emit(on_event, :session_started, %{session_id: tid})
    %{acc | thread_id: tid}
  end

  defp apply_message(%{"type" => "item.completed", "item" => %{"type" => "agent_message", "text" => text} = item}, on_event, acc)
       when is_binary(text) do
    emit(on_event, :delta, %{stream: :assistant, text: text})
    final = if item["phase"] == "final_answer", do: text, else: acc.final_answer
    %{acc | text_parts: [text | acc.text_parts], final_answer: final}
  end

  defp apply_message(%{"type" => "turn.completed", "usage" => %{} = u}, _on_event, acc) do
    input = u["input_tokens"] || 0
    output = u["output_tokens"] || 0
    cached = u["cached_input_tokens"] || 0
    thinking = u["reasoning_output_tokens"] || 0

    %{
      acc
      | usage: %{
          input_tokens: input,
          output_tokens: output,
          thinking_tokens: thinking,
          cache_read_tokens: cached,
          total_tokens: input + output
        }
    }
  end

  defp apply_message(%{"type" => "error", "message" => reason}, on_event, acc) do
    rl? = rate_limit_error?(reason)
    if rl?, do: emit(on_event, :rate_limited, %{pool_id: "codex", reason: to_string(reason)})
    %{acc | error: reason, rate_limited: acc.rate_limited or rl?}
  end

  defp apply_message(_, _on_event, acc), do: acc

  defp finalize_acc(acc, status) do
    text = acc.text_parts |> Enum.reverse() |> Enum.join("")
    json_candidate = acc.final_answer || List.first(acc.text_parts) || text

    %{
      status: status,
      text: acc.final_answer || text,
      structured_output: parse_possible_json(json_candidate),
      conversation_id: acc.thread_id,
      usage: acc.usage,
      cost_usd_micro: Pricing.estimate_micro_usd(acc.observed_model || "gpt-6.2-sol", acc.usage),
      observed_model: acc.observed_model,
      error: acc.error
    }
  end

  defp await_quota(port, deadline, buf) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      receive do
        {^port, {:data, {:noeol, chunk}}} ->
          await_quota(port, deadline, buf <> chunk)

        {^port, {:data, {:eol, chunk}}} ->
          case Jason.decode(buf <> chunk) do
            {:ok, %{"id" => 2, "result" => %{"rateLimits" => limits}}} ->
              case PoolSnapshot.normalize_codex(limits, DateTime.utc_now()) do
                nil -> {:ok, []}
                snap -> {:ok, [snap]}
              end

            {:ok, %{"id" => 2}} ->
              {:ok, []}

            _ ->
              await_quota(port, deadline, "")
          end

        {^port, {:exit_status, _}} ->
          {:error, :probe_exited}
      after
        remaining -> {:error, :timeout}
      end
    end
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

  defp rate_limit_error?(reason) do
    down = reason |> to_string() |> String.downcase()

    String.contains?(down, "rate limit") or
      String.contains?(down, "usage limit") or
      String.contains?(down, "quota") or
      String.contains?(down, "429") or
      String.contains?(down, "token_expired") or
      String.contains?(down, "token has expired") or
      String.contains?(down, "401 unauthorized")
  end

  defp emit(on_event, kind, payload) do
    on_event.(Event.new(kind, :codex, payload))
    :ok
  end
end
