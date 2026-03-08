# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.Cc.Seed do
  @moduledoc """
  Create the things a fresh deployment needs: the default keyspace and one administrator.

  Migrations already seed `default._default._default`; this task verifies it resolves, then
  creates an administrative user.

      mix cc.seed --username application

  The password is taken from `CC_SEED_PASSWORD`. If it is absent a random one is generated and
  printed **once** to stdout. Credentials are never accepted as command-line arguments: process
  arguments are visible to every user on the host (`SECURITY.md`).

  `--rotate` replaces the password of an existing user. Without it, an existing user is left
  alone, so re-running the task in a deployment script cannot silently invalidate credentials.
  """

  use Mix.Task

  alias CouchCorner.Auth.Users
  alias CouchCorner.Core.Namespace
  alias CouchCorner.Storage.{Catalog, Pools, Schema}

  @shortdoc "Create the default keyspace and an administrative user"

  @switches [url: :string, username: :string, rotate: :boolean, roles: :string]

  @impl true
  def run(args) do
    {opts, _rest, _invalid} = OptionParser.parse(args, strict: @switches)

    url =
      opts[:url] || System.get_env("DATABASE_URL") ||
        Application.get_env(:cc_storage, :database_url)

    if is_nil(url) do
      Mix.raise("DATABASE_URL is not set and --url was not given")
    end

    Schema.migrate!(url: url)

    children =
      Pools.child_specs(url: url, sizes: %{kv: 2, query: 1, admin: 2, migration: 1})

    {:ok, supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

    try do
      ensure_keyspace!()
      seed_user!(opts)
    after
      Supervisor.stop(supervisor)
    end
  end

  defp ensure_keyspace! do
    case Catalog.resolve(%Namespace{bucket: "default"}, :admin) do
      {:ok, ns} ->
        Mix.shell().info("keyspace ready: #{Namespace.path(ns)}")

      {:error, error} ->
        Mix.raise("default keyspace does not resolve: #{error.message}")
    end
  end

  defp seed_user!(opts) do
    username = opts[:username] || "application"
    roles = roles(opts)
    rotate? = Keyword.get(opts, :rotate, false)

    case Users.get(username) do
      {:ok, _user} when rotate? ->
        password = password!()
        {:ok, _} = Users.set_password(username, password)
        {:ok, _} = Users.set_roles(username, roles)
        Mix.shell().info("rotated password for #{username}")
        print_password(username, password)

      {:ok, _user} ->
        Mix.shell().info("user #{username} already exists; use --rotate to change its password")

      {:error, %{kind: :user_not_found}} ->
        password = password!()
        {:ok, _} = Users.create(username, password, roles: roles)
        Mix.shell().info("created user #{username} with roles #{Enum.join(roles, ", ")}")
        print_password(username, password)

      {:error, error} ->
        Mix.raise("cannot read users: #{error.message}")
    end
  end

  defp roles(opts) do
    case opts[:roles] do
      nil -> ["cluster_admin"]
      list -> list |> String.split(",") |> Enum.map(&String.trim/1)
    end
  end

  defp password! do
    System.get_env("CC_SEED_PASSWORD") ||
      Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
  end

  defp print_password(username, password) do
    if System.get_env("CC_SEED_PASSWORD") do
      Mix.shell().info("password for #{username} taken from CC_SEED_PASSWORD")
    else
      Mix.shell().info("""

      Generated password for #{username} (shown once, not stored anywhere):

          #{password}

      Put it in a secret store now. Set CC_SEED_PASSWORD to choose your own.
      """)
    end
  end
end
