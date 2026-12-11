defmodule CrescendoCore.MixProject do
  use Mix.Project

  def project do
    [
      app: :crescendo_core,
      version: "2.0.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :public_key, :ssl]
    ]
  end

  defp deps do
    [
      {:jason, "~> 1.4"},
      {:yaml_elixir, "~> 2.12"},
      {:solid, "~> 1.2"},
      {:mint, "~> 1.7"},
      {:mint_web_socket, "~> 1.0"},
      {:req, "~> 0.5"}
    ]
  end
end
