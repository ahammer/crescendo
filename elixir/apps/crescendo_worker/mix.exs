defmodule CrescendoWorker.MixProject do
  use Mix.Project

  def project do
    [
      app: :crescendo_worker,
      version: "2.0.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      escript: escript(),
      deps: deps()
    ]
  end

  def application do
    [
      mod: {CrescendoWorker.Application, []},
      extra_applications: [:logger, :crypto, :public_key, :ssl]
    ]
  end

  defp escript do
    [
      app: nil,
      main_module: CrescendoWorker.CLI,
      name: "crescendo-worker",
      path: "../../bin/crescendo-worker"
    ]
  end

  defp deps do
    [
      {:crescendo_core, in_umbrella: true},
      {:jason, "~> 1.4"},
      {:yaml_elixir, "~> 2.12"},
      {:mint_web_socket, "~> 1.0"},
      {:req, "~> 0.5"}
    ]
  end
end
