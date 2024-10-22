import Config

config :couchcorner, start_listeners: false
config :logger, level: :warning

config :cc_storage,
  database_url:
    System.get_env(
      "DATABASE_URL",
      "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test"
    ),
  pool_size: 4
