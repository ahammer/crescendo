import Config

config :phoenix, :json_library, Jason

config :crescendo_master,
  ecto_repos: [CrescendoMaster.Repo]

config :crescendo_master, CrescendoMaster.Repo,
  database: Path.expand("../tmp/crescendo_dev.db", __DIR__),
  pool_size: 5,
  journal_mode: :wal,
  foreign_keys: :on,
  busy_timeout: 5_000

config :crescendo_master, CrescendoMasterWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  render_errors: [
    formats: [html: CrescendoMasterWeb.ErrorHTML, json: CrescendoMasterWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: CrescendoMaster.PubSub,
  live_view: [signing_salt: "crescendo-v2-lv"],
  secret_key_base: String.duplicate("crescendo-v2-read-only-dashboard-", 3),
  check_origin: false,
  server: false

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:project, :work_item, :node_id, :lease_id, :provider, :run_id]

import_config "#{config_env()}.exs"
