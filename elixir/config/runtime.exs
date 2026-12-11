import Config

if config_path = System.get_env("CRESCENDO_CONFIG") do
  if config_path != "" do
    config :crescendo_master, :service_config_path, config_path
  end
end
