defmodule CrescendoCore.MCP.RemoteProxy do
  @moduledoc """
  Proxies local stdio MCP JSON-RPC requests from macOS/Windows chat sessions directly
  to Linux Master's private mTLS `/cluster/rpc` endpoint.
  """

  alias CrescendoCore.Cluster.TLS
  alias CrescendoCore.MCP.JsonRpc

  @doc "Runs a stdio MCP loop forwarding every JSON-RPC frame over mTLS to `rpc_url`."
  @spec run(String.t(), map(), keyword()) :: :ok | {:error, term()}
  def run(rpc_url, tls_config, opts \\ []) do
    input = Keyword.get(opts, :input, :stdio)
    output = Keyword.get(opts, :output, :stdio)
    ssl_opts = TLS.client_ssl_opts(tls_config, verify_hostname: Keyword.get(opts, :verify_hostname, false))

    JsonRpc.stdio_loop(input, output, %{}, fn msg, state ->
      case forward(rpc_url, msg, ssl_opts) do
        {:ok, nil} -> {nil, state}
        {:ok, reply} -> {reply, state}
        {:error, reason} -> {JsonRpc.error(msg["id"], -32_000, "Master RPC unreachable: #{inspect(reason)}"), state}
      end
    end)
  end

  @doc "Forwards a single JSON-RPC or CTL RPC map over mTLS HTTP POST to Linux Master."
  @spec forward(String.t(), map(), keyword()) :: {:ok, map() | nil} | {:error, term()}
  def forward(rpc_url, payload, ssl_opts) when is_binary(rpc_url) and is_map(payload) do
    case Req.post(rpc_url,
           json: payload,
           connect_options: [transport_opts: ssl_opts],
           receive_timeout: 60_000,
           retry: false
         ) do
      {:ok, %{status: 204}} -> {:ok, nil}
      {:ok, %{status: status, body: body}} when status in 200..299 and is_map(body) -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:http_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end
end
