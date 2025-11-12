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

config :cc_auth,
  # PBKDF2 cost for PLAIN verifiers. SCRAM iteration counts are stored per verifier.
  password_iterations: 210_000,
  auth_attempts_per_window: 60,
  auth_window_ms: 60_000,
  allow_insecure_plain: false

config :cc_sqlpp,
  # `cc_index` depends on this compiler for expression generation; the dependency is resolved
  # at runtime so that it stays one-directional.
  index_manager: CouchCorner.Index,
  max_concurrent_queries: 64,
  default_timeout_ms: 75_000,
  prepared_cache_size: 1_000

config :couchcorner,
  start_listeners: false

import_config "#{config_env()}.exs"
