# Runbook: CAS epoch after restore

## When

Only after restoring a PostgreSQL backup or performing point-in-time recovery to a point older
than the current CAS allocator state.

## Why

CAS tokens are `epoch << 48 | counter`. A restore rewinds the counter unless the epoch is
advanced, which could reissue tokens that clients already hold.

## Procedure

Stop every gateway. Advancing is refused while one is attached, which is a check on recent
heartbeats in `cc_system.gateways`, so a gateway that is still running makes the call fail rather
than do something unsafe.

Before:

```bash
psql "$DATABASE_URL" -tAc 'select epoch, last_cas from cc_system.cas_allocator'
```

Advance (there is no `couchcorner doctor` command in this release; this is the interface):

```bash
DATABASE_URL="$DATABASE_URL" /opt/couchcorner/bin/couchcorner eval '
{:ok, _} = Application.ensure_all_started(:cc_storage)
{:ok, _} = Supervisor.start_link(
  CouchCorner.Storage.Pools.child_specs(url: System.get_env("DATABASE_URL"),
    sizes: %{kv: 1, query: 1, admin: 2, migration: 1}), strategy: :one_for_one)
IO.inspect(CouchCorner.Storage.CASAllocator.advance_epoch())
'
# => {:ok, 2}
```

Then confirm and start the gateways again:

```bash
psql "$DATABASE_URL" -tAc 'select epoch from cc_system.cas_allocator'
```

## Verification

The call returns the new epoch. All gateways must be restarted to pick up tokens
from the new epoch. Clients holding old tokens will receive `CAS_MISMATCH`, which is the correct
and safe outcome.
