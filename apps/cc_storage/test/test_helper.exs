ExUnit.start(exclude: [:integration])

url =
  System.get_env("DATABASE_URL") ||
    Application.get_env(:cc_storage, :database_url) ||
    "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test"

Application.put_env(:cc_storage, :database_url, url)

case CouchCorner.Storage.Schema.migrate!(url: url) do
  versions ->
    if versions != [] do
      IO.puts("test schema migrated: #{Enum.join(versions, ", ")}")
    end
end

unless CouchCorner.Storage.Pools.up?(:kv) do
  children =
    CouchCorner.Storage.Pools.child_specs(
      url: url,
      sizes: %{kv: 6, query: 2, admin: 2, migration: 2}
    )

  {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
end

unless Process.whereis(CouchCorner.Storage.CASAllocator) do
  {:ok, _} = CouchCorner.Storage.CASAllocator.start_link(block_size: 100)
end
