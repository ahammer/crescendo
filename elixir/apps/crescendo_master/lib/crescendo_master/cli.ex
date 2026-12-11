defmodule CrescendoMaster.CLI do
  @moduledoc """
  Linux Master CLI entrypoint:

  - `crescendo master <crescendo.yml>` — start the full coordinator, private mTLS cluster (:4281), and read-only dashboard (:4280)
  - `crescendo mcp <crescendo.yml>` — run local stdio MCP server for chat-driven operator control
  - `crescendo ctl <crescendo.yml> <tool> [json_args]` — run an operator tool locally from shell
  - `crescendo cluster ca init <pki_dir>`
  - `crescendo cluster cert master <pki_dir> [--sans DNS:localhost,IP:192.168.1.10]`
  - `crescendo cluster bundle <pki_dir> <node_id> <master_url> [--os macos|windows|linux]`
  """

  alias CrescendoCore.Cluster.TLS
  alias CrescendoMaster.{Board, Config, MCPServer, Repo, Runtime}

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

  @doc "Executes a CLI subcommand without halting the VM (testable)."
  @spec run([String.t()]) :: :ok | {:error, String.t()}
  def run(["master", config_path]) do
    with {:ok, cfg} <- Config.load(config_path),
         {:ok, _} <- Application.ensure_all_started(:crescendo_master),
         {:ok, _pid} <- Runtime.start_link(cfg) do
      IO.puts(
        "Crescendo v2 Master listening: dashboard=http://#{cfg.server.host}:#{cfg.server.port} cluster=wss://#{cfg.cluster.host}:#{cfg.cluster.port}/cluster/ws"
      )

      Process.sleep(:infinity)
    else
      {:error, reason} -> {:error, "master failed to start: #{inspect(reason)}"}
    end
  end

  def run(["mcp", config_path]) do
    with {:ok, cfg} <- Config.load(config_path),
         :ok <- start_sqlite_only(cfg) do
      MCPServer.run_stdio(cfg.state_root)
    else
      {:error, reason} -> {:error, "mcp failed: #{inspect(reason)}"}
    end
  end

  def run(["ctl", config_path, tool_name | rest]) do
    args_json = Enum.at(rest, 0, "{}")

    with {:ok, cfg} <- Config.load(config_path),
         :ok <- start_sqlite_only(cfg),
         {:ok, args_map} <- Jason.decode(args_json) do
      msg = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => %{"name" => tool_name, "arguments" => args_map}}
      {reply, _} = MCPServer.handle(msg, %{initialized: true, operator: true, state_root: cfg.state_root})
      IO.puts(Jason.encode!(reply, pretty: true))
      :ok
    else
      {:error, reason} -> {:error, "ctl failed: #{inspect(reason)}"}
    end
  end

  def run(["cluster", "ca", "init", pki_dir]) do
    case TLS.init_ca(pki_dir) do
      {:ok, %{ca_cert: cert}} ->
        IO.puts("Cluster CA created: #{cert}")
        :ok

      {:error, reason} ->
        {:error, "ca init failed: #{inspect(reason)}"}
    end
  end

  def run(["cluster", "cert", "master", pki_dir | rest]) do
    {opts, _, _} = OptionParser.parse(rest, strict: [sans: :string, cn: :string])
    sans = (opts[:sans] || "DNS:localhost,IP:127.0.0.1") |> String.split(",", trim: true)

    case TLS.issue_server_cert(pki_dir, opts[:cn] || "crescendo-master", sans: sans) do
      {:ok, %{cert: cert}} ->
        IO.puts("Master server cert issued: #{cert}")
        :ok

      {:error, reason} ->
        {:error, "cert issue failed: #{inspect(reason)}"}
    end
  end

  def run(["cluster", "bundle", pki_dir, node_id, master_url | rest]) do
    {opts, _, _} = OptionParser.parse(rest, strict: [os: :string, slots: :integer, capabilities: :string, output: :string])
    os = opts[:os] || "macos"
    caps = if opts[:capabilities], do: String.split(opts[:capabilities], ",", trim: true), else: [os]
    bundle_opts = [os: os, slots: opts[:slots] || 2, capabilities: caps]
    bundle_opts = if opts[:output], do: Keyword.put(bundle_opts, :output_dir, opts[:output]), else: bundle_opts

    case TLS.create_worker_bundle(pki_dir, node_id, master_url, bundle_opts) do
      {:ok, out_dir} ->
        IO.puts("Worker mTLS bundle created at: #{out_dir}")
        :ok

      {:error, reason} ->
        {:error, "bundle creation failed: #{inspect(reason)}"}
    end
  end

  def run(_), do: {:error, usage()}

  defp start_sqlite_only(cfg) do
    Logger.configure(level: :error)
    File.mkdir_p!(cfg.state_root)
    Application.put_env(:crescendo_master, :state_root, cfg.state_root)
    repo_cfg = Application.get_env(:crescendo_master, Repo, [])
    Application.put_env(:crescendo_master, Repo, Keyword.put(repo_cfg, :database, cfg.database_path))

    with {:ok, _} <- Application.ensure_all_started(:ecto_sqlite3) do
      case Repo.start_link() do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
        other -> other
      end
      |> case do
        :ok ->
          path = Application.app_dir(:crescendo_master, "priv/repo/migrations")
          Ecto.Migrator.run(Repo, path, :up, all: true, log: false)
          Enum.each(cfg.projects, &Board.upsert_project/1)
          :ok

        err ->
          err
      end
    end
  end

  defp usage do
    """
    Usage:
      crescendo master <crescendo.yml>
      crescendo mcp <crescendo.yml>
      crescendo ctl <crescendo.yml> <tool_name> [json_args]
      crescendo cluster ca init <pki_dir>
      crescendo cluster cert master <pki_dir> [--sans DNS:localhost,IP:192.168.1.10]
      crescendo cluster bundle <pki_dir> <node_id> <master_url> [--os macos|windows|linux]
    """
  end
end
