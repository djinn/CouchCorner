# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCornerApp.MixProject do
  use Mix.Project

  def project do
    [
      app: :couchcorner,
      version: "0.13.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      mod: {CouchCorner.Application, []},
      extra_applications: [:logger, :crypto, :inets]
    ]
  end

  # The release application depends on every layer and on nothing outside them. A deployment
  # starts this one application; the layer applications are libraries, not services.
  defp deps do
    [
      {:cc_core, in_umbrella: true},
      {:cc_storage, in_umbrella: true},
      {:cc_auth, in_umbrella: true},
      {:cc_topology, in_umbrella: true},
      {:cc_protocol, in_umbrella: true},
      {:cc_kv, in_umbrella: true},
      {:cc_sqlpp, in_umbrella: true},
      {:cc_index, in_umbrella: true},
      {:cc_consistency, in_umbrella: true},
      {:cc_migration, in_umbrella: true},
      {:cc_management, in_umbrella: true}
    ]
  end
end
