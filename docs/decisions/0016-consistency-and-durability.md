# ADR 0016: A mutation token is a sequence number read under commit visibility

- Status: accepted
- Date: 2025-12-04
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Layer: L11 (`cc_consistency`)

## Context

Couchbase SDKs use mutation tokens for `at_plus` consistency: after a write they hold
`(bucket, vBucket, vBucket UUID, sequence)`, and a later read says "do not answer until you have
observed at least these". The specification requires that "sequence allocation and mutation
persistence remain consistent under concurrent transactions" and warns that a PostgreSQL
sequence alone does not guarantee commit ordering.

Durability is the other half of the same contract: levels 2 and 3 promise replica persistence
that a single PostgreSQL primary does not provide, and the specification's invariant is that
unsupported guarantees are never advertised.

## Decisions

### 1. The sequence is allocated in the mutation's transaction, and that is the whole mechanism

`Sequencer.next!/3` updates `cc_system.mutation_sequences` under a row lock, inside the
transaction that writes the document (ADR 0007). Its consequence is the one we need: the new
`last_seqno` is invisible to every other connection until the transaction commits, and it
disappears if the transaction rolls back.

So `at_plus` does not need a second log of "committed" mutations. Waiting until
`last_seqno >= token.sequence` is waiting until the mutation that consumed that sequence has
committed. The test that proves it starts a transaction, allocates a sequence, awaits with a
short timeout (times out), commits, and awaits again (succeeds immediately).

A PostgreSQL sequence (`nextval`) would not work: it is non-transactional by design, so a token
could be "satisfied" by a mutation that later rolled back.

### 2. A vBucket UUID mismatch is a different answer from a timeout

If the token names a UUID that is not the current one, the token refers to a previous
incarnation of the vBucket: its sequence numbers no longer mean anything. Returning a timeout
would tell the client "wait longer", which is wrong — no amount of waiting helps. The error is
`:mutation_token_mismatch` with the expected UUID in the details, and the code is documented as
CouchCorner's own until it is verified against the reference server.

### 3. `request_plus` is a marker, not a wait

On a single primary, any statement starts after every previously committed transaction, so
"observe what was acknowledged before this request" is satisfied by construction. The marker is
still taken (`Consistency.marker/1`), because the moment a replica read exists, the marker
becomes the thing that decides whether that read is fresh enough. Recording it now costs one
query; retrofitting it later would change every caller.

### 4. Ambiguous outcomes are classified, never retried blindly

`Consistency.classify/1` returns `:not_applied` for outcomes the server knows did not commit —
CAS mismatch, key exists, key not found, validation, authorisation, impossible durability — and
`:maybe_applied` for outcomes where the statement was sent and the answer was lost: timeouts,
transient failures, internal errors.

The distinction is the point of the module. Retrying a `:maybe_applied` upsert is safe only if
the caller made it idempotent; retrying a counter or an append is not. Nothing in CouchCorner
retries on the caller's behalf.

### 5. Durability is a deployment property

`KV.Durability` keeps the profile table, and `Consistency.check_durability/2` re-exports it so
that "impossible" is decided in one place. Under `single-primary`, level 1 (`majority`) is
accepted — the only node holding the data has acknowledged the commit — and levels 2 and 3 are
`durability_impossible`. Under `synchronous-replica`, all three are accepted. An unknown profile
raises `invalid_config` at resolution: a server that silently downgrades a guarantee is worse
than one that refuses to boot.

### 6. The `seqno` HELLO feature is not granted yet

`cc_consistency` can produce and wait on tokens, but mutation responses do not yet carry a token
in a framing extra. The `seqno` feature tells a client that they do: granting it now would make
an SDK build tokens that never arrive, and the failure would surface as an `at_plus` timeout in
application code rather than as a missing feature. It is removed from the granted list until the
delivery path exists, which is the same rule that keeps `snappy` and `unordered execution`
ungranted.

## Consequences

- `at_plus` correctness depends on the sequence row and the document row being in one
  transaction. Any future write path that allocates a sequence outside the transaction breaks it,
  so `Sequencer.next!/3` documents that it must be called with a connection inside a transaction.
- Polling has a fixed 10 ms interval. A blocked waiter is a process sleeping, not a busy loop;
  a large fan-out of waiters is bounded by the connection pool, not by CPU.
- Tokens are not yet observable by an SDK. Until they are, `at_plus` is available to CouchCorner's
  own components (DCP checkpoints, the migration verifier) and not to clients.
- `mutation_token_mismatch` uses code 5000 pending verification against the reference. A wrong
  code is visible in the conformance diff, which is the intended way to find it.
