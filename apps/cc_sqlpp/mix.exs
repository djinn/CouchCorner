# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CcSqlpp.MixProject do
  use Mix.Project

  def project do
    [
      app: :cc_sqlpp,
      version: "0.9.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:cc_core, in_umbrella: true},
      {:cc_storage, in_umbrella: true},
      {:cc_topology, in_umbrella: true},
      {:cc_auth, in_umbrella: true},
      {:cc_kv, in_umbrella: true},
      {:jason, "~> 1.4"},
      {:ranch, "~> 2.1"},
      {:telemetry, "~> 1.2"},
      {:stream_data, "~> 1.1", only: [:dev, :test]}
    ]
  end
end
