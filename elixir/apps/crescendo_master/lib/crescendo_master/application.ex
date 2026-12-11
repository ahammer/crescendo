defmodule CrescendoMaster.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children =
      case Application.get_env(:crescendo_master, :service_config_path) do
        path when is_binary(path) ->
          {:ok, config} = CrescendoMaster.Config.load(path)
          [{CrescendoMaster.Runtime, config}]

        _ ->
          []
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: CrescendoMaster.Supervisor)
  end
end
