import Config

# Runtime configuration. Everything here can be overridden by environment variables so that a
# release is deployable without rebuilding. Unknown configuration keys are rejected by
# CouchCorner.Core.Config.schema!/1 before this happens; see docs/operations.md.

# Logging is the first thing an operator turns up when something is wrong, so it is a runtime
# setting rather than a build-time one: CC_LOG_LEVEL=debug and restart.
config :logger,
  level:
    CouchCorner.Core.Config.env_enum(
      "CC_LOG_LEVEL",
      [:debug, :info, :warning, :error],
      Application.get_env(:logger, :level, :info)
    )

# `runtime.exs` is evaluated by Mix in dev and test as well as by a release at boot, so a value
# that is already configured (a test database, a small pool budget) is the default here rather
# than being overwritten with nothing. An environment variable still wins.
sizes = Application.get_env(:cc_storage, :pool_sizes, %{kv: 32, query: 16, admin: 4, migration: 8})

config :cc_storage,
  database_url: System.get_env("DATABASE_URL") || Application.get_env(:cc_storage, :database_url),
  pool_sizes: %{
    kv: CouchCorner.Core.Config.env_int("CC_POOL_KV", Map.get(sizes, :kv, 32)),
    query: CouchCorner.Core.Config.env_int("CC_POOL_QUERY", Map.get(sizes, :query, 16)),
    admin: CouchCorner.Core.Config.env_int("CC_POOL_ADMIN", Map.get(sizes, :admin, 4)),
    migration: CouchCorner.Core.Config.env_int("CC_POOL_MIGRATION", Map.get(sizes, :migration, 8))
  }

config :cc_auth,
  password_iterations: CouchCorner.Core.Config.env_int("CC_AUTH_PASSWORD_ITERATIONS", 210_000),
  auth_attempts_per_window: CouchCorner.Core.Config.env_int("CC_AUTH_ATTEMPTS_PER_WINDOW", 60),
  auth_window_ms: CouchCorner.Core.Config.env_int("CC_AUTH_WINDOW_MS", 60_000),
  # Never enable this outside local development; production_errors/2 rejects it.
  allow_insecure_plain: CouchCorner.Core.Config.env_bool("CC_AUTH_ALLOW_INSECURE_PLAIN", false)

config :cc_protocol,
  kv_port: CouchCorner.Core.Config.env_int("CC_KV_PORT", 11_207),
  kv_plaintext_port: CouchCorner.Core.Config.env_int("CC_KV_PLAINTEXT_PORT", 11_210),
  max_connections: CouchCorner.Core.Config.env_int("CC_MAX_CONNECTIONS", 10_000),
  max_inflight_per_connection: CouchCorner.Core.Config.env_int("CC_MAX_INFLIGHT", 128),
  max_frame_bytes: CouchCorner.Core.Config.env_int("CC_MAX_FRAME_BYTES", 33_554_432),
  allow_plaintext: CouchCorner.Core.Config.env_bool("CC_ALLOW_PLAINTEXT", false),
  tls_certfile: System.get_env("CC_TLS_CERTFILE"),
  tls_keyfile: System.get_env("CC_TLS_KEYFILE")

config :cc_sqlpp,
  query_port: CouchCorner.Core.Config.env_int("CC_QUERY_PORT", 18_093),
  query_plaintext_port: CouchCorner.Core.Config.env_int("CC_QUERY_PLAINTEXT_PORT", 8_093),
  max_concurrent_queries: CouchCorner.Core.Config.env_int("CC_MAX_CONCURRENT_QUERIES", 64),
  default_timeout_ms: CouchCorner.Core.Config.env_int("CC_QUERY_TIMEOUT_MS", 75_000)

config :cc_management,
  management_port: CouchCorner.Core.Config.env_int("CC_MANAGEMENT_PORT", 18_091),
  management_plaintext_port: CouchCorner.Core.Config.env_int("CC_MANAGEMENT_PLAINTEXT_PORT", 8_091),
  metrics_port: CouchCorner.Core.Config.env_int("CC_METRICS_PORT", 9_090)

config :couchcorner,
  start_listeners: CouchCorner.Core.Config.env_bool("CC_START_LISTENERS", true),
  node_name: System.get_env("CC_NODE_NAME", "couchcorner-1"),
  advertised_host: System.get_env("CC_ADVERTISED_HOST", "127.0.0.1"),
  durability_profile: System.get_env("CC_DURABILITY_PROFILE", "single-primary"),
  reference_profile: System.get_env("CC_REFERENCE_PROFILE", "couchbase-7.6")
