import Config

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id, :connection, :protocol, :opcode, :collection]

config :logger, level: :info

config :cc_core,
  # Applied by CouchCorner.Core.Config at boot; this is only a compile-time floor.
  config_file: nil

config :cc_storage,
  pool_size: 8,
  migration_lock_timeout_ms: 30_000

config :cc_protocol,
  max_frame_bytes: 33_554_432,
  max_inflight_per_connection: 128

config :cc_sqlpp,
  max_concurrent_queries: 64,
  default_timeout_ms: 75_000,
  prepared_cache_size: 1_000

config :couchcorner,
  start_listeners: false

import_config "#{config_env()}.exs"
