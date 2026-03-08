# Copyright (c) 2025-2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

# Starts the local development endpoints: KV on 11210, SQL++ on 8093 and the management API on
# 8091 (enough for an official SDK to bootstrap).
#
#   DATABASE_URL=postgres://... CC_ALLOW_PLAINTEXT=1 mix run scripts/query_server.exs
#
# This is not the production supervision tree (that arrives with the `couchcorner` release
# application); it is the smallest stack that exposes both protocols: storage pools, the CAS
# allocator, the authentication supervisor, a bucket, an administrative user, one KV listener and
# one query listener.

url =
  System.get_env("DATABASE_URL") ||
    Application.get_env(:cc_storage, :database_url) ||
    "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner"

bucket = System.get_env("CC_BUCKET", "default")
username = System.get_env("CC_USER", "application")
password = System.get_env("CC_PASSWORD", "hunter2")
kv_port = String.to_integer(System.get_env("CC_KV_PLAINTEXT_PORT", "11210"))
query_port = String.to_integer(System.get_env("CC_QUERY_PLAINTEXT_PORT", "8093"))
mgmt_port = String.to_integer(System.get_env("CC_MANAGEMENT_PLAINTEXT_PORT", "8091"))

Application.put_env(:cc_storage, :database_url, url)
Application.put_env(:cc_auth, :allow_insecure_plain, true)

alias CouchCorner.Auth.Users
alias CouchCorner.Storage.{CASAllocator, Catalog, Pools, Schema}

Schema.migrate!(url: url)

unless Pools.up?(:kv) do
  children = Pools.child_specs(url: url, sizes: %{kv: 8, query: 4, admin: 2, migration: 1})
  {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
end

unless Process.whereis(CASAllocator) do
  {:ok, _} = CASAllocator.start_link(block_size: 1_000)
end

unless Process.whereis(CouchCorner.Auth.Supervisor) do
  {:ok, _} = CouchCorner.Auth.Supervisor.start_link()
end

unless Process.whereis(CouchCorner.Topology.Supervisor) do
  {:ok, _} = CouchCorner.Topology.Supervisor.start_link()
end

case Catalog.create_bucket(bucket, pool: :admin) do
  {:ok, _} -> :ok
  {:error, %{kind: :conflict}} -> :ok
  {:error, error} -> raise "could not create bucket #{bucket}: #{inspect(error)}"
end

case Users.get(username) do
  {:ok, _} ->
    {:ok, _} = Users.set_password(username, password)
    {:ok, _} = Users.set_roles(username, ["cluster_admin"])

  {:error, _} ->
    {:ok, _} = Users.create(username, password, roles: ["cluster_admin"])
end

# `mix run` starts the umbrella's applications first, and `:couchcorner` is now one of them: in
# dev it binds listeners by itself. Starting a second set on the same ports is an `eaddrinuse`
# that looks like a broken development environment, so the listeners below are only started when
# the application has not already bound them (for example under `mix run --no-start`).
own_listeners =
  if CouchCorner.Application.bound_port(:cc_kv_plaintext) == :undefined do
    {:ok, _} =
      Supervisor.start_link(
        [
          CouchCorner.Protocol.Listener.child_spec(
            ref: :cc_dev_kv,
            port: kv_port,
            num_acceptors: 4
          ),
          CouchCorner.SQLPP.Listener.child_spec(
            ref: :cc_dev_query,
            port: query_port,
            num_acceptors: 4
          ),
          CouchCorner.Management.Listener.child_spec(
            ref: :cc_dev_management,
            port: mgmt_port,
            num_acceptors: 4
          )
        ],
        strategy: :one_for_one
      )

    :started
  else
    :already_running
  end

IO.puts(
  "CouchCorner KV on 127.0.0.1:#{kv_port}, SQL++ on 127.0.0.1:#{query_port} " <>
    "and management on 127.0.0.1:#{mgmt_port}, " <>
    "bucket #{bucket}, user #{username} (listeners: #{own_listeners})"
)

Process.sleep(:infinity)
