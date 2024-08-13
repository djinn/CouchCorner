# Operations

## Required components

1. CouchCorner gateway (one or more instances, stateless).
2. PostgreSQL 17+ primary, with the deployment's own standby/failover tooling if required.

Nothing else is mandatory. No Redis, no ZooKeeper, no message broker.

## Configuration

Configuration is YAML with environment overrides. Unknown keys are a startup error - a typo in
a durability profile must never be ignored.

```yaml
server:
  node_name: couchcorner-1
  advertised_host: 10.0.0.11

  kv:
    port: 11207
    plaintext_port: 11210
    tls: true
    max_connections: 10000
    max_inflight_per_connection: 128
    max_frame_bytes: 33554432

  query:
    port: 18093
    max_concurrent_queries: 64
    default_timeout_ms: 75000

  management:
    port: 18091
    metrics_port: 9090

postgres:
  url_env: DATABASE_URL
  pools: {kv: 32, query: 16, admin: 4, migration: 8}

storage:
  initial_partitions: 16
  cas_block_size: 10000

maintenance:
  expiration: {enabled: true, batch_size: 1000, interval_ms: 5000}

compatibility:
  reference_profile: couchbase-7.6
  durability_profile: single-primary
  unsupported_operation_policy: reject
```

Environment overrides use `CC_` plus the path: `CC_SERVER__KV__PORT=11210`.

Production refuses to start when TLS is disabled, when no credentials are configured, or when
`CC_ALLOW_PLAINTEXT` is not explicitly true.

## Connection budget

Each gateway opens at most `kv + query + admin + migration` connections (60 by default). Keep
`gateways * budget + standby headroom <= max_connections` on PostgreSQL. Exceeding the server's
capacity turns a latency problem into an outage.

## Startup and shutdown

- Startup applies migrations under a PostgreSQL advisory lock, so concurrently starting
  gateways cannot race. A gateway that cannot acquire the lock waits, bounded by
  `CC_MIGRATION_LOCK_TIMEOUT_MS`.
- Readiness (`/couchcorner/v1/ready`) is true only when storage is reachable, the catalog is
  loaded and listeners are bound.
- Shutdown stops accepting new connections, drains in-flight requests up to
  `server.shutdown_grace_ms`, then closes pools. Uncommitted work is rolled back by PostgreSQL.

## Backups

Back up PostgreSQL with the customer's existing tooling. A logical backup of the `cc_*` schemas
is sufficient; there is no gateway-side state to back up.

After restoring an older backup, advance the CAS epoch:

```bash
couchcorner doctor --advance-cas-epoch --database-url "$DATABASE_URL"
```

Skipping this can reissue CAS tokens that clients already hold for newer documents.

## Upgrades

1. Apply the release to one gateway, drain it, restart it. It applies migrations.
2. Verify `/couchcorner/v1/ready` and a KV round trip.
3. Repeat for remaining gateways.

Rolling upgrades are supported within a minor version. A major schema upgrade requires the
`storage.schema_upgrade_policy: stop-the-world` setting and a maintenance window.

## Metrics to alert on

| Signal | Threshold guidance |
| --- | --- |
| `cc_kv_request_duration` p99 | above the workload SLO for 5 minutes |
| `cc_pg_pool_waiting` | sustained above zero |
| `cc_query_compile_errors` | any increase after a deploy |
| `cc_expiration_backlog` | growing across three samples |
| `cc_auth_failures` | spike, or failures for one user across instances |
| `cc_unsupported_operations` | any increase in a certified profile |
| `cc_durability_impossible` | any occurrence |

## Runbooks

- `docs/runbooks/failover.md`
- `docs/runbooks/cas-epoch.md`
- `docs/runbooks/stuck-migration.md`
- `docs/runbooks/query-hotspot.md`
