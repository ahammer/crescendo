defmodule CrescendoCore.MCP.JsonRpc do
  @moduledoc """
  Shared MCP JSON-RPC 2.0 protocol helpers and stdio loop used by both local Linux
  `CrescendoMaster.MCPServer` and remote mTLS `CrescendoCore.MCP.RemoteProxy`.
  """

  @supported_versions ~w(2025-11-25 2025-06-18 2025-03-26 2024-11-05)

  @doc "Returns the negotiated MCP protocol version."
  @spec negotiate_version(String.t() | nil) :: String.t()
  def negotiate_version(version) when is_binary(version) do
    if version in @supported_versions, do: version, else: hd(@supported_versions)
  end

  def negotiate_version(_), do: hd(@supported_versions)

  @doc "Constructs a JSON-RPC 2.0 success response."
  @spec result(term(), map()) :: map()
  def result(id, payload), do: %{"jsonrpc" => "2.0", "id" => id, "result" => payload}

  @doc "Constructs a JSON-RPC 2.0 error response."
  @spec error(term(), integer(), String.t()) :: map()
  def error(id, code, message), do: %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}

  @doc "Constructs an MCP `tools/call` success envelope."
  @spec tool_ok(term(), map() | list() | String.t()) :: map()
  def tool_ok(id, data) do
    text = if is_binary(data), do: data, else: Jason.encode!(data)

    payload = %{
      "content" => [%{"type" => "text", "text" => text}],
      "isError" => false
    }

    payload = if is_map(data), do: Map.put(payload, "structuredContent", data), else: payload
    result(id, payload)
  end

  @doc "Constructs an MCP `tools/call` error envelope."
  @spec tool_error(term(), String.t()) :: map()
  def tool_error(id, message) do
    result(id, %{"content" => [%{"type" => "text", "text" => message}], "isError" => true})
  end

  @doc "Runs a newline-delimited JSON-RPC stdio loop invoking `handler.(decoded_msg, state)` -> `{reply_or_nil, next_state}`."
  @spec stdio_loop(IO.device(), IO.device(), term(), (map(), term() -> {map() | nil, term()})) :: :ok | {:error, term()}
  def stdio_loop(input, output, state, handler) when is_function(handler, 2) do
    case IO.gets(input, "") do
      :eof ->
        :ok

      {:error, reason} ->
        {:error, reason}

      line ->
        trimmed = String.trim(line)

        if trimmed == "" do
          stdio_loop(input, output, state, handler)
        else
          {reply, next_state} =
            case Jason.decode(trimmed) do
              {:ok, msg} when is_map(msg) -> handler.(msg, state)
              _ -> {error(nil, -32_700, "Parse error: invalid JSON"), state}
            end

          if reply, do: IO.puts(output, Jason.encode!(reply))
          stdio_loop(input, output, next_state, handler)
        end
    end
  end
end
