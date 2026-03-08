# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CcIndex.MixProject do
  use Mix.Project

  def project do
    [
      app: :cc_index,
      version: "0.10.0",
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

  # `cc_index` depends on `cc_sqlpp`, not the other way round: index expressions are SQL++
  # expressions, and generating them anywhere else would give the compiler and the index manager
  # two descriptions of the same value. The executor reaches this module through
  # `:cc_sqlpp, :index_manager` so the dependency stays one-directional.
  defp deps do
    [
      {:cc_core, in_umbrella: true},
      {:cc_storage, in_umbrella: true},
      {:cc_topology, in_umbrella: true},
      {:cc_auth, in_umbrella: true},
      {:cc_kv, in_umbrella: true},
      {:cc_sqlpp, in_umbrella: true},
      {:jason, "~> 1.4"},
      {:stream_data, "~> 1.1", only: [:dev, :test]}
    ]
  end
end
