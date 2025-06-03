ExUnit.start(exclude: [:integration])

url =
  System.get_env("DATABASE_URL") ||
    Application.get_env(:cc_storage, :database_url) ||
    "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test"

Application.put_env(:cc_storage, :database_url, url)
Application.put_env(:cc_auth, :password_iterations, 1_000)
# The socket tests authenticate over plaintext; production refuses this combination.
Application.put_env(:cc_auth, :allow_insecure_plain, true)

CouchCorner.Storage.Schema.migrate!(url: url)

unless CouchCorner.Storage.Pools.up?(:kv) do
  children =
    CouchCorner.Storage.Pools.child_specs(
      url: url,
      sizes: %{kv: 8, query: 2, admin: 2, migration: 1}
    )

  {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
end

unless Process.whereis(CouchCorner.Storage.CASAllocator) do
  {:ok, _} = CouchCorner.Storage.CASAllocator.start_link(block_size: 1_000)
end

unless Process.whereis(CouchCorner.Auth.Supervisor) do
  {:ok, _} = CouchCorner.Auth.Supervisor.start_link()
end

# `mix test` runs the whole umbrella in one database. Earlier apps' tests create and mutate an
# `application` user, so the socket tests must establish their own credentials rather than
# inherit whatever the previous app left behind.
_ = CouchCorner.Auth.Users.delete("application")
{:ok, _} = CouchCorner.Auth.Users.create("application", "hunter2", roles: ["cluster_admin"])
