# Runbook: CAS epoch after restore

## When

Only after restoring a PostgreSQL backup or performing point-in-time recovery to a point older
than the current CAS allocator state.

## Why

CAS tokens are `epoch << 48 | counter`. A restore rewinds the counter unless the epoch is
advanced, which could reissue tokens that clients already hold.

## Procedure

```bash
couchcorner doctor --check --database-url "$DATABASE_URL"
couchcorner doctor --advance-cas-epoch --database-url "$DATABASE_URL"
couchcorner doctor --check --database-url "$DATABASE_URL"
```

`--advance-cas-epoch` is refused while any gateway is running against the database (it checks
`cc_system.gateways` heartbeats). Stop the gateways first.

## Verification

The command prints the previous and new epoch. All gateways must be restarted to pick up tokens
from the new epoch. Clients holding old tokens will receive `CAS_MISMATCH`, which is the correct
and safe outcome.
