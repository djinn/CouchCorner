# 0005 - CAS tokens are allocated durably in reserved blocks

- Status: accepted
- Date: 2025-09-02
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Deciders: storage, consistency

## Context

Couchbase CAS is a 64-bit opaque token that changes on every successful mutation and never
regresses. Clients use it for optimistic concurrency, and SDKs cache it. A token that repeats
after a restart or a restore allows a stale update to succeed: exactly the corruption the token
exists to prevent.

Local counters (`:counters`, `System.unique_integer`) violate this across restarts. A plain
PostgreSQL sequence is durable but, with caching, can hand out values that are lost on crash and
therefore reused later during recovery.

## Decision

A single row in `cc_system.cas_allocator` holds the high-water mark. A gateway reserves a block
of `block_size` (default 10,000) in one transaction:

```sql
UPDATE cc_system.cas_allocator
SET last_cas = last_cas + block_size, updated_at = now()
WHERE id = 1
RETURNING last_cas, block_size, epoch;
```

Tokens issued are `epoch << 48 | value`. The epoch starts at 1 and is advanced manually after
restoring a backup taken before the current allocator state. A gateway that crashes loses at
most its unspent block; no token is ever reissued.

## Consequences

- One round trip per 10,000 mutations, not per mutation.
- After a restore, the operator must run `couchcorner doctor --advance-cas-epoch`; the CLI
  refuses to start a `migrate verify` against a target whose epoch is lower than the source's.
- Token ordering is monotonic per block but not globally contiguous. Couchbase clients treat CAS
  as opaque, so this is compliant; our tests assert inequality, not sequence.

## Evidence required to revisit

Failover and restore tests (specification §53) confirming no reuse across promotion,
`pg_basebackup` restore and PITR.
