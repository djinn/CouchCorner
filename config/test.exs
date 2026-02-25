import Config

config :couchcorner, start_listeners: false
config :logger, level: :warning

config :cc_storage,
  database_url:
    System.get_env(
      "DATABASE_URL",
      "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test"
    ),
  pool_size: 4,
  # The release application starts its own pools before the first test case runs. Sixteen test
  # databases sharing one PostgreSQL server cannot each afford the production budget of sixty
  # connections, so the test environment's budget is ten.
  pool_sizes: %{kv: 4, query: 2, admin: 2, migration: 2}
