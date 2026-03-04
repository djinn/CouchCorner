# Operations

The long version of this file is `docs/deployment.md`. This is the reference an operator keeps
open: what the components are, what the settings mean, and what to do when something is wrong.

## Required components

1. CouchCorner gateway (one or more instances, stateless).
2. PostgreSQL 17+ primary, with the deployment's own standby/failover tooling if required.

Nothing else is mandatory. No Redis, no ZooKeeper, no message broker, no extensions in the
database.

## Configuration

Configuration is a schema-checked file with environment overrides, and a release reads its
values at boot from the environment. Unknown keys are a startup error - a typo in a durability
profile must never be ignored.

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

Environment overrides use `CC_` plus the path: `CC_SERVER__KV__PORT=11210`. A release defines
its own flat spellings for the same values (`CC_KV_PORT`, `CC_POOL_KV`, ...); the full table is
appendix A of `docs/deployment.md`.

Production refuses to start when no transport is enabled (no TLS files and
`CC_ALLOW_PLAINTEXT` not explicitly true). There is no mode in which a gateway comes up unable to
accept a connection.

## Connection budget

Each gateway opens at most `kv + query + admin + migration` connections (60 by default). Keep
`gateways * budget + standby headroom <= max_connections` on PostgreSQL. Exceeding the server's
capacity turns a latency problem into an outage, and the error arrives as
`FATAL 53300 sorry, too many clients already` in the gateway log.

## Startup and shutdown

- Startup order is: migrations, then storage and supervisors, then seeding, then listeners. A
  health probe cannot report ready before the configured administrator exists, so a first boot
  does not answer `401` to a client that arrived early.
- Migrations run under a PostgreSQL advisory lock, so concurrently starting gateways cannot race.
  A gateway that cannot acquire the lock waits, bounded by `CC_MIGRATION_LOCK_TIMEOUT_MS`.
- Readiness is `GET /couchcorner/v1/health`: `200` when storage is reachable and a listener is
  bound, `503` when it is not. It requires no credentials and returns only `status` and
  `version`.
- Shutdown drains in-flight requests, then closes pools. Uncommitted work is rolled back by
  PostgreSQL. `bin/couchcorner stop` asks the node to stop in order; `SIGTERM` to the BEAM does
  the same.

## Backups

Back up PostgreSQL with the customer's existing tooling. A logical backup of the `cc_*` schemas
is sufficient; there is no gateway-side state to back up, and no gateway-side inventory to keep
in step with a restore.

After restoring an older backup, advance the CAS epoch before serving clients. Stopping every
gateway keeps the operation legal - it refuses while gateways are attached:

```bash
DATABASE_URL=... /opt/couchcorner/bin/couchcorner eval '
{:ok, _} = Application.ensure_all_started(:cc_storage)
{:ok, _} = Supervisor.start_link(
  CouchCorner.Storage.Pools.child_specs(url: System.get_env("DATABASE_URL"),
    sizes: %{kv: 1, query: 1, admin: 2, migration: 1}), strategy: :one_for_one)
IO.inspect(CouchCorner.Storage.CASAllocator.advance_epoch())
'
```

Skipping this can reissue CAS tokens that clients already hold for newer documents. (There is no
`couchcorner doctor` command in this release; the call above is the interface.)

## Upgrades

1. Apply the release to one gateway, drain it, restart it. It applies migrations.
2. Verify `/couchcorner/v1/health` and a KV round trip.
3. Repeat for remaining gateways.

Rolling upgrades are supported within a minor version. A schema change is forward-only: rolling
back across one needs the database restored as well, and then a CAS epoch advance.

## Monitoring

The Prometheus endpoint on 9090 is **not implemented** in this release. It is advertised in the
cluster configuration because real 7.6 nodes advertise it, and nothing listens there. There are
no `cc_*` metrics yet (roadmap L13, `cc_telemetry`).

Until then, alert on what exists:

| Signal | Where | Threshold guidance |
| --- | --- | --- |
| Readiness | `GET /couchcorner/v1/health` | non-200 for two consecutive probes |
| Storage errors | gateway log, `database unavailable` | any occurrence |
| Connection saturation | PostgreSQL `pg_stat_activity` per database | above 80% of `max_connections` |
| Pool waits | PostgreSQL `pg_stat_activity` with `application_name = 'couchcorner-*'` in `wait_event = 'client_read'` | sustained |
| Slow statements | PostgreSQL `log_min_duration_statement` | any increase after a deploy |
| Expiration backlog | `SELECT count(*) FROM cc_data.documents WHERE expires_at < now()` | growing across three samples |
| Auth failures | gateway log, 401 counts per user | spike, or one user across instances |
| Guarantee violations | gateway log, `durability_impossible`, `migration failed` | any occurrence |

## Runbooks

- `docs/runbooks/failover.md`
- `docs/runbooks/cas-epoch.md`
- `docs/runbooks/stuck-migration.md`
- `docs/runbooks/query-hotspot.md`
