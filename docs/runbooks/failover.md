# Runbook: PostgreSQL failover

## Symptom

Gateway metrics show `cc_pg_pool_waiting` rising, KV operations returning `TMPFAIL`, query
endpoints returning `503`, readiness false.

## Immediately

1. Confirm the database state with the deployment's own tooling. CouchCorner does not elect a
   primary.
2. Check gateway logs for `Postgrex` disconnect reasons, not for application errors - the
   application has no failover logic by design.
3. If the primary is gone and a standby is being promoted, do nothing to the gateways. Pools
   reconnect with backoff and readiness flips back automatically.

## After promotion

1. Verify `/couchcorner/v1/ready` on every gateway.
2. Run `couchcorner doctor` against each gateway. It checks catalog readability, CAS allocator
   epoch alignment and mutation sequence sanity.
3. Run a KV round trip and one query from the runbook script.

## Do not

- Restart gateways to "help" failover. Restarting only loses caches and in-flight requests.
- Reuse a stale primary after a split brain. If you suspect split brain, stop all gateways,
  determine the authoritative database, then start gateways against it.
- Advance the CAS epoch unless a restore happened. Advancing it invalidates tokens held by
  clients and breaks optimistic concurrency.
