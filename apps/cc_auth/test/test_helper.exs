ExUnit.start(exclude: [:integration])

url =
  System.get_env("DATABASE_URL") ||
    Application.get_env(:cc_storage, :database_url) ||
    "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test"

Application.put_env(:cc_storage, :database_url, url)
# Tests exercise the mechanics, not the KDF's work factor. Production uses 210,000 rounds.
Application.put_env(:cc_auth, :password_iterations, 1_000)

CouchCorner.Storage.Schema.migrate!(url: url)

# `mix test` at the umbrella root runs every app in one node and does not stop the previous
# app's processes, so bootstrapping has to be idempotent.
unless CouchCorner.Storage.Pools.up?(:kv) do
  children =
    CouchCorner.Storage.Pools.child_specs(
      url: url,
      sizes: %{kv: 4, query: 2, admin: 2, migration: 1}
    )

  {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
end

unless Process.whereis(CouchCorner.Auth.Supervisor) do
  {:ok, _} = CouchCorner.Auth.Supervisor.start_link()
end
