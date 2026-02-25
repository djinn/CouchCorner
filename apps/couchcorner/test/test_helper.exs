ExUnit.start(exclude: [:integration])

url =
  System.get_env("DATABASE_URL") ||
    Application.get_env(:cc_storage, :database_url) ||
    "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test"

# The release application does not start its own supervision tree under `mix test` (see
# `CouchCorner.Application.test_mode?/0`), so the suites that need storage start exactly what
# they need. `config/test.exs` caps the pool budget: a test database cannot afford the
# production sixty connections.
Application.put_env(:cc_storage, :database_url, url)
Application.put_env(:cc_auth, :password_iterations, 1_000)
Application.put_env(:cc_management, :management_plaintext_port, 0)

if url =~ ~r{^postgres(ql)?://} do
  CouchCorner.Storage.Schema.migrate!(url: url)

  unless CouchCorner.Storage.Pools.up?(:kv) do
    sizes =
      Application.get_env(:cc_storage, :pool_sizes, %{kv: 4, query: 2, admin: 2, migration: 2})

    children = CouchCorner.Storage.Pools.child_specs(url: url, sizes: sizes)
    {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
  end

  unless Process.whereis(CouchCorner.Storage.CASAllocator) do
    {:ok, _} = CouchCorner.Storage.CASAllocator.start_link(block_size: 1_000)
  end
end
