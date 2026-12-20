defmodule CrescendoMaster.Runtime do
  @moduledoc """
  Top-level runtime supervisor booted by `crescendo master <crescendo.yml>`:

  1. Ensures SQLite database + migrations and upserts configured projects.
  2. Auto-provisions self-signed mTLS CA + master server cert if `pki_dir` is empty.
  3. Starts `PubSub`, `NodeRegistry` (with embedded local Linux worker), `LeaseManager`,
     `QuotaProbe`, `Governor`, `Orchestrator`, private mTLS `ControlPlug` (`:4281`),
     and the lean strictly read-only Phoenix LiveView dashboard (`:4280`).
  """

  use Supervisor
  require Logger

  alias CrescendoCore.Cluster.TLS
  alias CrescendoMaster.{Board, DiskHygiene, Governor, Orchestrator, QuotaProbe, Repo}
  alias CrescendoMaster.Cluster.{ControlPlug, LeaseManager, NodeRegistry}
  alias CrescendoWorker.HealthProbe

  @spec start_link(CrescendoMaster.Config.t()) :: Supervisor.on_start()
  def start_link(config) when is_map(config) do
    Supervisor.start_link(__MODULE__, config, name: __MODULE__)
  end

  @impl true
  def init(config) do
    File.mkdir_p!(config.state_root)
    Application.put_env(:crescendo_master, :state_root, config.state_root)
    Application.put_env(:crescendo_master, :service_config, config)

    repo_cfg = Application.get_env(:crescendo_master, Repo, [])
    Application.put_env(:crescendo_master, Repo, Keyword.put(repo_cfg, :database, config.database_path))

    endpoint_cfg = Application.get_env(:crescendo_master, CrescendoMasterWeb.Endpoint, [])

    Application.put_env(
      :crescendo_master,
      CrescendoMasterWeb.Endpoint,
      Keyword.merge(endpoint_cfg,
        server: true,
        http: [ip: parse_ip(config.server.host), port: config.server.port]
      )
    )

    cluster_children = maybe_cluster_listener(config)

    children =
      [
        {Phoenix.PubSub, name: CrescendoMaster.PubSub},
        Repo,
        {Task, fn -> bootstrap_database_and_local_worker(config) end},
        NodeRegistry,
        {LeaseManager,
         registry: NodeRegistry, artifacts_root: Path.join(config.state_root, "artifacts"), lease_grace_ms: config.cluster.lease_grace_ms},
        {QuotaProbe,
         agy_command: get_in(config.providers, ["agy", "command"]) || "agy",
         codex_command: get_in(config.providers, ["codex", "command"]) || "codex",
         pool_rules: config.pool_rules,
         disabled_pools: disabled_pools(config.providers)},
        {Governor, projects: config.projects, slots: config.cluster.local_worker.slots, quiet_windows: config.quiet_windows},
        {Orchestrator, state_root: config.state_root},
        {DiskHygiene, config: config},
        CrescendoMasterWeb.Endpoint
      ] ++ cluster_children

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc "Runs DB migrations, upserts configured projects, and registers the embedded local Linux worker."
  @spec bootstrap_database_and_local_worker(CrescendoMaster.Config.t()) :: :ok
  def bootstrap_database_and_local_worker(config) do
    Repo.migrate!()
    Enum.each(config.projects, &Board.upsert_project/1)
    register_local_worker(config)
    :ok
  end

  defp register_local_worker(%{cluster: %{local_worker: %{enabled: true} = lw}} = config) do
    # Wait briefly for NodeRegistry to finish starting in supervisor order
    wait_for_process(NodeRegistry, 20)
    File.mkdir_p!(lw.workspace_root)
    probe = HealthProbe.probe(config.providers, workspace_root: lw.workspace_root)

    {:ok, _} =
      NodeRegistry.register_node(%{
        node_id: lw.node_id,
        transport: :local,
        os: probe["os"],
        arch: probe["arch"],
        hostname: probe["hostname"],
        slots: lw.slots,
        priority: lw.priority,
        capabilities: Enum.uniq(lw.capabilities ++ [probe["os"], probe["arch"]]),
        locks: lw.locks,
        providers: probe["providers"],
        disk: probe["disk"],
        workspace_root: lw.workspace_root,
        providers_cfg: config.providers
      })

    Logger.info("Registered embedded local worker #{lw.node_id} (os=#{probe["os"]}, slots=#{lw.slots})")
  end

  defp register_local_worker(_), do: :ok

  defp maybe_cluster_listener(%{cluster: %{enabled: false}}), do: []

  defp maybe_cluster_listener(%{cluster: cluster}) do
    ensure_pki!(cluster.pki_dir)

    ssl_opts =
      TLS.server_ssl_opts(%{
        cacertfile: Path.join(cluster.pki_dir, "ca.pem"),
        certfile: Path.join(cluster.pki_dir, "master.pem"),
        keyfile: Path.join(cluster.pki_dir, "master.key")
      })

    plug_opts = [
      registry: NodeRegistry,
      lease_manager: LeaseManager,
      heartbeat_interval_ms: cluster.heartbeat_interval_ms,
      lease_grace_ms: cluster.lease_grace_ms
    ]

    [
      Supervisor.child_spec(
        {Bandit,
         plug: {ControlPlug, plug_opts},
         scheme: :https,
         ip: parse_ip(cluster.host),
         port: cluster.port,
         thousand_island_options: [transport_options: ssl_opts]},
        id: :cluster_control_endpoint
      )
    ]
  end

  defp ensure_pki!(pki_dir) do
    ca = Path.join(pki_dir, "ca.pem")
    srv = Path.join(pki_dir, "master.pem")

    unless File.regular?(ca) do
      {:ok, _} = TLS.init_ca(pki_dir)
      Logger.info("Initialized new Cluster CA in #{pki_dir}")
    end

    unless File.regular?(srv) do
      {:ok, _} = TLS.issue_server_cert(pki_dir, "crescendo-master", sans: ["DNS:localhost", "IP:127.0.0.1"])
      Logger.info("Issued default Master server certificate in #{pki_dir}")
    end

    :ok
  end

  defp parse_ip(host) when is_binary(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, tuple} -> tuple
      _ -> {127, 0, 0, 1}
    end
  end

  defp disabled_pools(providers) when is_map(providers) do
    [
      if(get_in(providers, ["agy", "enabled"]) == false, do: ["agy:gemini", "agy:3p"], else: []),
      if(get_in(providers, ["claude", "enabled"]) == false, do: ["claude"], else: []),
      if(get_in(providers, ["codex", "enabled"]) == false, do: ["codex"], else: [])
    ]
    |> List.flatten()
  end

  defp disabled_pools(_), do: []

  defp wait_for_process(_name, 0), do: :ok

  defp wait_for_process(name, attempts) do
    if Process.whereis(name) do
      :ok
    else
      Process.sleep(25)
      wait_for_process(name, attempts - 1)
    end
  end
end
