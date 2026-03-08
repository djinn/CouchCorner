# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

# Starts a local KV endpoint for development and conformance runs.
#
#   DATABASE_URL=postgres://... CC_ALLOW_PLAINTEXT=1 mix run scripts/kv_server.exs
#
# This is not the production supervision tree (that arrives with the `couchcorner` release
# application); it is the smallest stack that exposes the binary protocol: storage pools, the CAS
# allocator, the authentication supervisor, a bucket and an administrative user.

url =
  System.get_env("DATABASE_URL") ||
    Application.get_env(:cc_storage, :database_url) ||
    "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner"

bucket = System.get_env("CC_BUCKET", "default")
username = System.get_env("CC_USER", "application")
password = System.get_env("CC_PASSWORD", "hunter2")
port = String.to_integer(System.get_env("CC_KV_PLAINTEXT_PORT", "11210"))

Application.put_env(:cc_storage, :database_url, url)
# Development only: the conformance client uses SCRAM, but PLAIN is advertised here so the
# authentication cases can exercise the mechanism matrix over plaintext.
Application.put_env(:cc_auth, :allow_insecure_plain, true)

alias CouchCorner.Auth.Users
alias CouchCorner.Storage.{CASAllocator, Catalog, Pools, Schema}
alias CouchCorner.Protocol.Listener

Schema.migrate!(url: url)

unless Pools.up?(:kv) do
  children = Pools.child_specs(url: url, sizes: %{kv: 8, query: 2, admin: 2, migration: 1})
  {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
end

unless Process.whereis(CASAllocator) do
  {:ok, _} = CASAllocator.start_link(block_size: 1_000)
end

unless Process.whereis(CouchCorner.Auth.Supervisor) do
  {:ok, _} = CouchCorner.Auth.Supervisor.start_link()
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

{:ok, _} =
  Supervisor.start_link(
    [Listener.child_spec(ref: :cc_dev_kv, port: port, num_acceptors: 4)],
    strategy: :one_for_one
  )

IO.puts("CouchCorner KV listening on 127.0.0.1:#{port}, bucket #{bucket}, user #{username}")
Process.sleep(:infinity)
