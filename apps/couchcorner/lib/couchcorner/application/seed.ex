# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Application.Seed do
  @moduledoc """
  First-administrator creation for container deployments.

  `mix cc.seed` is the operator's path on a virtual machine: it prints a generated password once
  and a human writes it down. A container has no such moment, so the release application seeds
  from `CC_SEED_USERNAME` and `CC_SEED_PASSWORD` and refuses to start if the password is missing.

  Refusing is deliberate. Generating a password and logging it would put the administrator
  credential in the container log; starting without a user would leave a gateway that accepts no
  connections. An explicit environment variable is the only option that is neither.

  Re-running is safe: an existing user is left alone unless `CC_SEED_ROTATE=true`, so restarting
  a container cannot silently invalidate the credentials the application is using.
  """

  require Logger

  alias CouchCorner.Auth.Users
  alias CouchCorner.Core.Namespace
  alias CouchCorner.Storage.Catalog

  @spec run() :: :ok | {:error, term()}
  def run do
    username = System.get_env("CC_SEED_USERNAME") || "application"
    password = System.get_env("CC_SEED_PASSWORD")
    roles = roles()

    cond do
      is_nil(password) or password == "" ->
        Logger.error("CC_AUTO_SEED=true requires CC_SEED_PASSWORD")
        {:error, :seed_password_missing}

      true ->
        with :ok <- keyspace(),
             :ok <- user(username, password, roles) do
          :ok
        end
    end
  end

  defp keyspace do
    case Catalog.resolve(%Namespace{bucket: "default"}, :admin) do
      {:ok, namespace} ->
        Logger.info("keyspace ready: #{Namespace.path(namespace)}")
        :ok

      {:error, error} ->
        Logger.error("default keyspace does not resolve: #{error.message}")
        {:error, :keyspace_missing}
    end
  end

  defp user(username, password, roles) do
    case Users.get(username) do
      {:ok, _user} ->
        if truthy?(System.get_env("CC_SEED_ROTATE")) do
          {:ok, _} = Users.set_password(username, password)
          {:ok, _} = Users.set_roles(username, roles)
          Logger.info("rotated password for #{username}")
        else
          Logger.info("user #{username} already exists; leaving credentials unchanged")
        end

        :ok

      {:error, %{kind: :user_not_found}} ->
        create(username, password, roles)

      {:error, error} ->
        Logger.error("could not read #{username} from the user table: #{error.message}")
        {:error, :seed_failed}
    end
  end

  # Two gateways starting at the same moment both find the user absent and both try to create
  # it. The loser gets a unique violation, and that is the correct outcome for the cluster: the
  # user exists, created with the same password from the same environment. Failing the boot here
  # would mean a rolling deployment could not scale past one replica.
  defp create(username, password, roles) do
    case Users.create(username, password, roles: roles) do
      {:ok, _user} ->
        Logger.info("created administrative user #{username}")
        :ok

      {:error, %{kind: :conflict}} ->
        Logger.info("user #{username} was created concurrently; leaving credentials unchanged")
        :ok

      {:error, error} ->
        Logger.error("could not create #{username}: #{inspect(error)}")
        {:error, :seed_failed}
    end
  end

  defp roles do
    case System.get_env("CC_SEED_ROLES") do
      nil -> ["cluster_admin"]
      value -> String.split(value, ",", trim: true)
    end
  end

  defp truthy?(value), do: value in ["1", "true", "TRUE", "yes", "on"]
end
