import Config

config :crescendo_master, CrescendoMaster.Repo,
  database: Path.expand("../tmp/crescendo_test.db", __DIR__),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 5

config :crescendo_master,
  start_runtime: false,
  governor_warm_up_ms: 0

config :crescendo_worker,
  start_runtime: false

config :logger, level: :warning
