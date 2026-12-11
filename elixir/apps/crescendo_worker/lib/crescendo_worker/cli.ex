defmodule CrescendoWorker.CLI do
  @moduledoc """
  Cross-platform CLI entrypoint for `crescendo-worker` (Linux, macOS, Windows):

  - `crescendo-worker run <worker.yml>` — runs the thin workstream executor daemon dialing Master over mTLS
  - `crescendo-worker mcp <worker.yml>` — runs a local stdio MCP proxy forwarding to Linux Master over mTLS
  - `crescendo-worker ctl <worker.yml> <method> [json_args]` — runs an operator control RPC over mTLS
  """

  alias CrescendoCore.Cluster.TLS
  alias CrescendoCore.MCP.RemoteProxy
  alias CrescendoWorker.{Client, Config}

  @spec main([String.t()]) :: no_return()
  def main(args) do
    case run(args) do
      :ok ->
        System.halt(0)

      {:error, msg} ->
        IO.puts(:stderr, msg)
        System.halt(1)
    end
  end

  @doc "Executes a worker CLI command synchronously (testable without halting the VM)."
  @spec run([String.t()]) :: :ok | {:error, String.t()}
  def run(["run", config_path]) do
    with {:ok, cfg} <- Config.load(config_path),
         {:ok, _} <- Application.ensure_all_started(:crescendo_worker),
         {:ok, _pid} <- Client.start_link(config: cfg, name: CrescendoWorker.Client) do
      Process.sleep(:infinity)
    else
      {:error, reason} -> {:error, "worker failed to start: #{inspect(reason)}"}
    end
  end

  def run(["mcp", config_path]) do
    with {:ok, cfg} <- Config.load(config_path),
         {:ok, _} <- Application.ensure_all_started(:req) do
      RemoteProxy.run(cfg.rpc_url, cfg.tls)
    else
      {:error, reason} -> {:error, "mcp proxy failed: #{inspect(reason)}"}
    end
  end

  def run(["ctl", config_path, tool_name | rest]) do
    args_json = Enum.at(rest, 0, "{}")

    with {:ok, cfg} <- Config.load(config_path),
         {:ok, _} <- Application.ensure_all_started(:req),
         {:ok, args_map} <- Jason.decode(args_json),
         ssl_opts = TLS.client_ssl_opts(cfg.tls, verify_hostname: false),
         payload = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => %{"name" => tool_name, "arguments" => args_map}},
         {:ok, reply} <- RemoteProxy.forward(cfg.rpc_url, payload, ssl_opts) do
      IO.puts(Jason.encode!(reply, pretty: true))
      :ok
    else
      {:error, reason} -> {:error, "ctl failed: #{inspect(reason)}"}
    end
  end

  def run(_), do: {:error, "Usage: crescendo-worker <run|mcp|ctl> <worker.yml> [...]"}
end
