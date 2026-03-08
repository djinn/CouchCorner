# 0007 - Mutation sequences are allocated inside the mutating transaction

- Status: accepted
- Date: 2026-09-08
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Deciders: consistency, replication

## Context

DCP checkpoints, `at_plus` scan vectors, observe and `GET_ALL_VB_SEQNOS` all depend on a
per-vBucket sequence number that advances with mutations and is visible in commit order. A
PostgreSQL sequence allocates outside transaction control: a transaction that later aborts
leaves a gap, and a transaction that allocates early can commit after a transaction that
allocated later, producing a sequence order that disagrees with visibility. DCP consumers rely
on "seqno N is a prefix of the data" to checkpoint safely.

## Decision

Sequence numbers are rows in `cc_system.mutation_sequences`, keyed by `(bucket_id, vbucket)`,
incremented under `SELECT ... FOR UPDATE` inside the same transaction as the document mutation.
The mutation journal row records the same number. Commit order and sequence order therefore
agree per vBucket, and a crashed gateway leaves no gap: the row update rolls back with the
mutation.

Allocation is batched only when the caller can tolerate gaps (for example bulk import), and
bulk import uses a separate mode that DCP checkpoints treat as a snapshot boundary.

## Consequences

- Every mutation takes a short row lock on its vBucket sequence row. Contention is bounded by
  vBucket spread; a 1,024-vBucket map makes collisions rare.
- Throughput on a single hot vBucket is limited by that row lock, measured in the hot-key
  benchmark rather than assumed.
- Checkpoint commits and mutation commits use one transaction, satisfying the "checkpoint
  describes exactly the mutations it covers" rule.

## Evidence required to revisit

Consistency and DCP tests (specification §53) including rollback, interrupted streams and
bulk-import snapshot boundaries.
