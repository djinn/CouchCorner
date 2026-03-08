# Copyright (c) 2024-2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.MixProject do
  use Mix.Project

  @version "0.13.0"
  @source_url "https://github.com/djinn/CouchCorner"

  def project do
    [
      apps_path: "apps",
      version: @version,
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      releases: releases(),
      source_url: @source_url,
      docs: [main: "readme", extras: ["README.md", "docs/architecture.md"]]
    ]
  end

  defp deps do
    []
  end

  defp aliases do
    [
      "test.unit": ["test --exclude integration"],
      "test.integration": ["test --only integration"],
      "cc.migrate": ["cmd mix cc.migrate"],
      "cc.seed": ["cmd mix cc.seed"]
    ]
  end

  defp releases do
    [
      couchcorner: [
        version: @version,
        applications: [couchcorner: :permanent],
        include_executables_for: [:unix],
        strip_beams: Mix.env() == :prod
      ]
    ]
  end
end
