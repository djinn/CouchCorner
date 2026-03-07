# Build roadmap and layer log

The project is built in layers. A layer is only closed when its exit condition is demonstrated
by an executable test, not by code review alone. This file records the order and the evidence.

| Layer | Scope | Exit condition | Closed |
| --- | --- | --- | --- |
| L0 | Specification and canonical case format | The target, the case schema and the classification rules are written down | 2024-08 |
| L1 | `cc_core` | Config rejects unknown fields; error catalogue maps to protocol and HTTP | 2024-09 |
| L2 | `cc_storage` | Migrations apply twice safely; documents survive restart byte-exactly | 2024-10 |
| L3 | `cc_topology` | Stable vBucket map and manifest revisions across restarts | 2024-11 |
| L4 | `cc_protocol` codec | Property tests: round-trip, fragmentation, pipeline, malformed frames | 2024-12 |
| L5 | `cc_auth` | SCRAM-256/512 exchange verified against RFC vectors; RBAC denies cross-namespace | 2025-01 |
| L6 | `cc_kv` | CAS race, expiry-over-insert, counters under concurrency | 2025-03 |
| L7 | `cc_protocol` sessions | Socket-level HELLO/SASL/CRUD with standard and flexible framing; official SDK bootstrap still needs the management config endpoint | 2025-06 (partial) |
| L7.5 | `conformance` harness | Runner, self-tested oracle, isolation check and an executable corpus; a differential run needs a pinned reference | 2025-07 |
| L8 | Subdocuments | Multi-path atomicity and rollback on failure | 2025-08 |
| L9 | `cc_sqlpp` | P0 grammar parses; results match reference for the certified corpus | 2025-10 |
| L10 | `cc_index` | Index invariance: same results before, during and after index lifecycle | 2025-11 |
| L11 | `cc_consistency` | Mutation tokens survive restart; impossible durability rejected | 2025-12 |
| L12 | `cc_migration` | Offline round trip verifies chunk hashes, bodies, datatype, flags and absolute expiry; an interrupted import resumes | 2026-01 |
| L12.5 | `cc_assessor` | Report conforms to specification §21.5; no payload leaves the environment | open |
| L13a | `cc_management` | An SDK can read `/pools`, a bucket config and the manifest; administration changes are authorised and visible immediately | 2026-02 |
| L13b | `:couchcorner` release application | A release starts with no Mix, migrates and seeds before binding, answers an unauthenticated health probe; two gateways against one database both boot, share data and survive one being stopped; it can be installed on RDS, RHEL, Ubuntu and Docker | 2026-03 |
| L13 | Operations | Console, telemetry, runbooks, 72-hour soak harness | open |

## What each layer taught us

**L2 - storage.** The dual raw/JSONB representation was kept because storing only JSONB loses
duplicate keys, number formatting and invalid UTF-8 that KV clients can legitimately write.
Measured cost: roughly 1.6x storage for JSON documents. The trade-off is recorded in
`docs/decisions/0004-dual-representation.md`.

**L4 - protocol.** Flexible framing is not a variant of the standard header. For both magic
`0x08` and `0x18` the second byte pair is `framing extras length | key length`, not a 16-bit
key length. Assuming the standard layout silently corrupts every flexible request. The decoder
validates the negotiated framing before interpreting any other field.

**L7 - Sessions.** Three wire details are easy to get wrong and are now covered by an
independent test client that does not share the server's encoder:

* `SET`/`ADD`/`REPLACE` accept an empty extras block as `flags = 0, expiry = 0`. SDKs send eight
  bytes, but rejecting the empty form turns a legal request into `EINVAL`.
* `GETK` echoes the document key, not the collection-id-prefixed key that arrived on the wire.
  The ULEB128 prefix is transport encoding, not part of the key.
* Durability framing extras decode to a level *name*; `cc_kv` resolves numeric levels. The two
  representations meet in one small mapping in the session rather than leaking atoms into the
  storage contract.

The official Python SDK could not complete bootstrap yet: it discovers the cluster through the
management HTTP endpoint (`:8091`), which belongs to `cc_management`. The session layer is
complete enough that the remaining work is the config endpoint, not the KV protocol.

**L7.5 - Conformance harness.** The first executable corpus found two defects the unit suites
could not see.

* SCRAM authentication dropped the server-final signature (`v=...`). The unit test client used the
  exchange state directly and never verified the signature, so the omission passed. Every real
  SCRAM client verifies it, which means no SDK could have authenticated. The signature is now
  part of `Sasl.step/3`'s contract and is asserted by both suites.
* APPEND/PREPEND ignored the CAS carried on the wire. `Documents.concat/5` had no CAS predicate
  and the session did not pass `frame.cas` through, so a compare-and-swap degraded into an
  unconditional write while still returning success. Fixed in both places; a stale append now
  returns `CAS_MISMATCH` and leaves the document untouched.

Both are the same lesson: a test that shares assumptions with the implementation cannot falsify
them. The runner therefore implements the wire format itself and the oracle has its own tests.

**L6 - KV.** Two lessons from this layer are recorded because both were silent under a
single-threaded test suite.

The first is that a statement inside a transaction must use the transaction's connection.
`Pools.query/4` checks out a *second* connection; a read-modify-write path that did this held one
connection while waiting for another from the same pool. It passed every sequential test and
deadlocked at eight concurrent writers. Every transaction body in `cc_storage` now uses the
connection it was given, and `Sequencer.next!/3` documents that a connection is not a pool name.

The second concerns counters. A row lock protects a row that exists; two transactions that both
see "missing" can both insert. Counter creation is now serialised by a transaction-scoped
advisory lock keyed by `(collection, key)`, and the concurrency test primes the counter and then
runs 25 simultaneous increments. Creating a counter stores `initial` and does **not** apply the
delta, which is reference behaviour and is now asserted explicitly rather than inferred.

Insert over an expired-but-present document was the first genuinely hard case.
Deleted rows and expired rows look identical to a naive "row exists" check. Insert now
classifies inside one statement: `ON CONFLICT DO NOTHING`, then a conditional takeover of the
expired row, then a single classification query that distinguishes present, expired and
absent.

**L8 - Subdocuments.** The engine is a pure function over decoded JSON, and that shape is the
whole design.

`Subdoc.mutate/2` applies the entire operation list in memory and returns `{:error, index, status}`
for the first failure. Nothing reaches storage unless every operation succeeded, so "no partially
applied subdocument mutation may become visible" (SPECS 12) holds by construction rather than by
a compensating write. The caller (`KV.subdoc_mutate/4`) then performs the write inside the normal
row lock plus the `(collection, key)` advisory lock, so a concurrent mutation still serialises.

Three wire details cost time:

* An `ARRAY_INSERT` carries its position in the *path* (`tags[1]`), not in a separate field. The
  first implementation looked for a position argument that never arrives.
* A failing multi-lookup path has a zero-length value, which is not an empty string. The client
  reports `None`, so a case can assert "absent" without conflating it with "empty".
* Subdocument extras are `path_len | flags` with an optional trailing expiry or document-flags
  block. The parser accepts every documented length rather than rejecting what SDKs actually send.

The reference semantics that surprised us: a counter at a missing path creates the value when the
parent exists, zero and non-integer deltas are rejected rather than treated as no-ops, and int64
overflow is an error, not a wrap.

**L9 - SQL++.** MISSING is not NULL, but the fix was smaller than expected. PostgreSQL's `->`
already returns SQL NULL for an absent key and `jsonb` `'null'` for a key whose value is JSON
null, so no sentinel was needed; what was needed was to stop treating the two as interchangeable.
`IS NULL` had to become `IS NOT NULL AND jsonb_typeof(x) = 'null'`, projection had to omit SQL
NULL fields instead of rendering them, and every comparison had to be wrapped so that a JSON null
operand yields NULL rather than false. That wrapper is the difference between "Carol has no
nickname" and "Carol has a nickname that is null", and it is visible on every query.

Three more things were learned from cases rather than from the grammar:

* The SQL++ type order has to be one definition. `ORDER BY`, `MIN`/`MAX` and range comparisons
  each needed it, and the first range comparison compared type ranks with `>=`, so `3 >= 3`
  (equal rank, different type) matched before the same-type comparison ran. Ranking compares
  strictly; only then does the type-specific comparison decide.
* A predicate is a value. `SELECT RAW $1 IS NULL` is how a client asks whether an optional
  argument was supplied; the first compiler refused it as "a comparison that is not a
  predicate". Predicates in a value position now produce a JSON boolean, and an undecided one
  produces null.
* Aggregates skip JSON null as well as MISSING. The first `MIN` over `[3, "a", null]` returned
  null, which is the one answer that is never useful.

Two details cost a debugging session each. `SELECT DISTINCT city ... ORDER BY city` is rejected
by PostgreSQL unless the sort expression is in the select list, so the compiler wraps the query
and orders on `q.result -> 'field'`. And mutations that write through `cc_kv` must select
`cas::text`: Postgrex decodes NUMERIC as `Decimal`, and the CAS allocator takes an integer.

**L11 - consistency.** The mutation token turned out to be free: the sequence is allocated inside
the mutation's transaction, so a token's visibility *is* commit visibility. Waiting for
`last_seqno >= sequence` is waiting for the commit, with no second log to maintain. The test that
matters is the negative one — allocate a sequence in an open transaction, await, time out, commit,
await again — because it fails if anyone ever moves the allocation outside the transaction.

Two smaller decisions came from the same place. A vBucket UUID mismatch is not a timeout: no
amount of waiting will satisfy a token from a previous incarnation, so it is a distinct error.
And the `seqno` HELLO feature is no longer granted, because mutation responses do not carry a
token yet; granting it would make SDKs build tokens that never arrive.

**L10 - indexes.** `CREATE INDEX` succeeding proves nothing, so the exit condition is a sequence
of identical answers: before the index exists, with it online, after a mutation that moves a
document between indexed values, and after it is dropped. That sequence found two problems a
single "create succeeded" test never would.

The first is that an index expression is a SQL++ expression, so it has to come from the same
generator as the queries. Generating it anywhere else is not a shortcut, it is a second dialect
that looks right in the catalog and never matches. `cc_index` therefore depends on the compiler
rather than the other way round, and `cc_sqlpp` reaches the index manager through configuration.

The second is immutability. PostgreSQL marks `to_jsonb(anyelement)` STABLE, so a partial index
predicate containing a literal -- which is most useful predicates -- is rejected outright. The
fix is a one-line `IMMUTABLE` wrapper for the types the compiler actually produces, not a
reimplementation of literal rendering. The same detour exposed a real query bug: the numeric
branch of a type-ordered comparison was cast for rows whose value was a string, which raised
`invalid_text_representation`; every branch is now guarded by `jsonb_typeof`, because PostgreSQL
may evaluate any branch of an `OR`.

The partitioned table shaped the build. A partitioned index cannot be created concurrently in one
statement, so it is built per partition, created `ON ONLY` on the parent, and the partitions are
attached. Reading the attached set first makes an interrupted build resumable instead of
permanently stuck on "partition already attached".


**L12 - migration.** The offline round trip looks trivial until it is written down. Three
representations had to be chosen, and the default in each case is wrong.

A body is bytes, not JSON. The natural exporter decodes and re-encodes, which normalises
whitespace, collapses duplicate keys and refuses a binary document that a KV client is entitled
to write. Base64 costs a third of the file size and makes the export a faithful copy; the tests
carry a body of `0xFF 0xFE 0x00 0x01` specifically so this cannot regress.

Expiry is an absolute instant. A relative TTL exported and imported a week later means a week
more life, which is a different document. Storing milliseconds and converting back also makes an
already-expired document expressible, which is the honest outcome: it arrived expired, it did not
fail to arrive.

Verification is two questions. "Do the files hash?" and "does the database hold what the files
describe?" sound like one, and are not. The second is the one a cutover depends on, so it
compares body hashes, datatype, flags and expiry per chunk and reports missing keys and
mismatched fields separately. Two test failures while building it were both in the test, not the
code — damaging `"n": 3` in a file whose bodies are base64, and importing into a collection that
had not been emptied — which is the useful kind of failure: it showed the test was asserting what
it thought rather than what the format says.

The import writes through the storage layer, not `cc_kv`. An imported document never had a
mutation, so minting a token for it would be a fiction, and allocating a fresh CAS keeps a stale
client from the source cluster from winning a compare-and-swap here.


**L13a - management bootstrap.** The bootstrap documents already existed: `cc_topology` had been
generating them for `GET_CLUSTER_CONFIG` since L3. The layer is therefore HTTP parsing,
authentication, authorisation and routing — and one decision, which is to serve the topology it
already has rather than a second builder written to look like Couchbase's HTTP shapes. Two
builders drift; one cannot.

The parts that are missing matter as much as the parts that are present. Statistics, rebalance
and security administration return `404`. The specification forbids inventing operational
statistics for an administrative client, and a `200` with plausible zeros reads as "idle", which
is worse than an honest absence.

Creation invalidates the topology cache before it responds. Provisioning scripts create a bucket
and bootstrap immediately; a one-second TTL must not turn that into a race, and the cache is
there to spare the catalog, not to hide a change from its creator.

The installed Python SDK build (4.7.0) aborts inside its own C++ core before it opens a socket —
`tao::json::events::from_string: 1:1: no valid JSON` on connection-string parsing — so SDK
bootstrap could not be exercised here. The endpoints are instead asserted with a raw HTTP/1.1
client, the same way the conformance runner avoids sharing assumptions with the server. A
successful `curl` proves the document; it does not prove an SDK boots, and this log does not
claim it does.

**L13b - the deployment is the release application.** The layer that made this a product rather
than a tree of libraries was not a feature; it was the removal of Mix from the start path. What
the layer had to decide:

* listeners bind *after* migrations and seeding, so a health probe cannot go green before the
  administrator the operator configured exists. Before this, a first boot answered `401` to any
  client that arrived in the first hundred milliseconds, and that is indistinguishable from a
  broken deployment.
* seeding tolerates losing the create race. It did not: a second gateway starting against a fresh
  database exited with "User already exists", which means a rolling deployment could not scale
  past one replica. The rehearsal starts both at once precisely to keep that honest.
* `sslmode` never degrades. `prefer` does not fall back to plaintext, and a verifying mode
  without a CA file is a configuration error. `scripts/check_sslmode.sh` is the executable
  version of that paragraph, run against a server with a self-signed certificate so that
  verification has something to refuse.
* listeners bind `0.0.0.0` and advertise `CC_ADVERTISED_HOST`. Binding loopback by default is
  how a container comes up healthy and unreachable.

The first version of this work also found two bugs on the operator path rather than the request
path: a pool that could not connect raised while formatting its own error (a struct passed to a
`Map.new/2`), and a Unix-socket URL was silently reinterpreted as TCP. Both are fixed with tests,
and both were found by trying to deploy rather than by reading the code.

**L13b extension - packaging.** Shipping the release meant shipping what the guide promises: a
gateway image, a PostgreSQL image with the container-sized settings, and an all-in-one for
evaluation, built and published by the repository rather than by whoever remembers. The lesson
here was about verification, not features: the first draft of the publishing workflow looked
right and was wrong twice over — tags joined into one argument, and a smoke-test step reading a
variable that only existed because an earlier step had exported it. It was found by executing the
workflow's own `run:` blocks locally with the event set to `pull_request`, which is a cheap habit
worth keeping. What is still unproven is the push itself and the arm64 build; both are recorded as
unexercised in `docs/deployment.md` §8.10 rather than described as working.

## Next

1. The assessor (L12.5): discovery inputs, static analysis and the §21.5 report schema.
2. DCP consumer for online and shadow migration (L12 extension); checkpoints commit with the
   mutations they represent.
3. Exercise official SDK bootstrap against `:8091` once a working SDK build is available; the
   endpoints and their shapes are covered by the management tests.
4. DCP producer reliability under rollback (L11 extension).
5. Transaction compatibility (staged mutations, conflict detection) behind an explicit
   workload profile.
6. Phoenix LiveView console replacing the interim Plug pages.
7. Partition-layout decision with workload benchmarks (specification §53).
8. `cc_telemetry`: the Prometheus endpoint on 9090 that the cluster configuration already
   advertises (L13). Until then, `docs/operations.md` lists what to alert on instead.
9. An operator CLI (`doctor`): migrations, seeding and CAS epoch advance without `eval`
   one-liners; the procedures in `docs/runbooks` are the specification for it.
10. The unpublished legs of the image pipeline: the first `v*` tag is what exercises
    `podman manifest push` and the arm64 build under qemu. Until then `docs/deployment.md` §8.10
    says they have not run.

## Postscript: two bugs worth remembering

**Purge by ctid.** Deleting expired documents with `WHERE ctid IN (...)` looked correct and
passed a single-collection test. On a partitioned table, `ctid` is only unique within a
partition, so the statement deleted unrelated rows in other partitions. Physical cleanup now
deletes by `(collection_id, document_key)`. The storage invariants test for "purge removes
exactly this collection" caught it because the test created two collections.

**CAS zero.** The allocator's initial in-memory state was `next: 0, max: 0`, which the
"do I have a token left?" check interpreted as yes, handing out CAS 0. CAS 0 means "no CAS" in
the protocol, so a conditional replace could have become unconditional. The allocator now starts
empty and always reserves a block first.
