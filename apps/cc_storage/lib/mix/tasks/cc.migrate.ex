# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.Cc.Migrate do
  @shortdoc "Apply CouchCorner storage migrations"
  @moduledoc """
  Apply pending PostgreSQL migrations.

      mix cc.migrate

  Requires `DATABASE_URL` (or `config :cc_storage, database_url: ...`). Migrations are applied
  under a transaction-scoped advisory lock, so starting several gateways at once is safe.
  """

  use Mix.Task

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.config")

    {opts, _argv, _invalid} = OptionParser.parse(args, strict: [url: :string, partitions: :integer])

    url =
      opts[:url] || System.get_env("DATABASE_URL") ||
        Application.get_env(:cc_storage, :database_url) ||
        Mix.raise("DATABASE_URL is not set")

    Application.put_env(:cc_storage, :database_url, url)

    applied = CouchCorner.Storage.Schema.migrate!(url: url, partitions: opts[:partitions])

    case applied do
      [] -> Mix.shell().info("schema is up to date")
      versions -> Mix.shell().info("applied: #{Enum.join(versions, ", ")}")
    end
  end
end
