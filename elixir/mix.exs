defmodule Crescendo.Umbrella.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "2.0.0",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      releases: releases(),
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit, :public_key, :ssl, :crypto]
      ]
    ]
  end

  defp deps do
    [
      {:burrito, "~> 1.5", only: :prod, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get"],
      lint: ["specs.check", "credo --strict"],
      build: ["compile"]
    ]
  end

  defp releases do
    [
      crescendo_master_native: [
        applications: [
          crescendo_core: :permanent,
          crescendo_worker: :permanent,
          crescendo_master: :permanent
        ]
      ],
      crescendo_worker_native: [
        applications: [
          crescendo_core: :permanent,
          crescendo_worker: :permanent
        ]
      ],
      crescendo_master: [
        applications: [
          crescendo_core: :permanent,
          crescendo_worker: :permanent,
          crescendo_master: :permanent
        ],
        steps: [:assemble, &Burrito.wrap/1],
        burrito: [
          targets: [
            linux_x86_64: [os: :linux, cpu: :x86_64],
            linux_arm64: [os: :linux, cpu: :aarch64]
          ]
        ]
      ],
      crescendo_worker: [
        applications: [
          crescendo_core: :permanent,
          crescendo_worker: :permanent
        ],
        steps: [:assemble, &Burrito.wrap/1],
        burrito: [
          targets: [
            linux_x86_64: [os: :linux, cpu: :x86_64],
            linux_arm64: [os: :linux, cpu: :aarch64],
            macos_arm64: [os: :darwin, cpu: :aarch64],
            macos_x86_64: [os: :darwin, cpu: :x86_64],
            windows_x86_64: [os: :windows, cpu: :x86_64]
          ]
        ]
      ]
    ]
  end
end
