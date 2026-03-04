# Runbook: PostgreSQL failover

## Symptom

The health endpoint returns `503`, KV operations return `TMPFAIL`, query endpoints return `503`,
and the gateway log says `database unavailable`. There are no gateway metrics in this release
(9090 is advertised and not served); PostgreSQL's own `pg_stat_activity` is where pool pressure
shows up.

## Immediately

1. Confirm the database state with the deployment's own tooling. CouchCorner does not elect a
   primary.
2. Check gateway logs for `Postgrex` disconnect reasons, not for application errors - the
   application has no failover logic by design.
3. If the primary is gone and a standby is being promoted, do nothing to the gateways. Pools
   reconnect with backoff and readiness flips back automatically.

## After promotion

1. Verify `GET /couchcorner/v1/health` on every gateway - `200` means the pools reconnected.
2. Confirm the catalog is readable and the allocator epoch is what you expect:

   ```bash
   psql "$DATABASE_URL" -tAc 'select epoch, last_cas from cc_system.cas_allocator'
   psql "$DATABASE_URL" -tAc 'select count(*) from cc_catalog.buckets'
   ```

3. Run a KV round trip and one query (`scripts/synthetic_workload.py` does both if you want more
   than one).

## Do not

- Restart gateways to "help" failover. Restarting only loses caches and in-flight requests.
- Reuse a stale primary after a split brain. If you suspect split brain, stop all gateways,
  determine the authoritative database, then start gateways against it.
- Advance the CAS epoch unless a restore happened. Advancing it invalidates tokens held by
  clients and breaks optimistic concurrency.
