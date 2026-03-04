# Architecture

CouchCorner is an Elixir/OTP umbrella application in front of PostgreSQL. The gateway is
stateless with respect to durable data: every acknowledgement that matters has already been
committed by PostgreSQL.

```
             ┌──────────────────────────────────────────────────────────────┐
 11207/TLS   │ cc_protocol        frame codec, session, feature negotiation │
 11210/tcp   │   └── Session ──► cc_kv ──► cc_storage ──► PostgreSQL        │
             │                     └──► cc_consistency (tokens, durability) │
 18093/TLS   │ cc_sqlpp HTTP ──► parser ──► compiler ──► cc_storage         │
 8093/tcp    │                     └──► cc_index (DDL, eligibility)         │
 18091/TLS   │ cc_management HTTP ──► cc_topology, cc_auth, cc_index         │
 8091/tcp    │ cc_web console ──► management routers                        │
 9090/tcp    │ cc_telemetry ──► Prometheus exposition                        │
             └──────────────────────────────────────────────────────────────┘
```

## Supervision tree

The release application is `apps/couchcorner`; it is what a deployment starts (ADR 0019). It
starts, in this order:

1. **Migrations**, before any process exists (`CC_AUTO_MIGRATE`), under a transaction-scoped
   advisory lock so that concurrently starting gateways apply them once.
2. `CouchCorner.Storage.Pools` - four bounded `Postgrex` pools (`kv`, `query`, `admin`,
   `migration`), each a named child. A pool that cannot start stops the node: serving without
   storage would produce false acknowledgements. Sizes come from `CC_POOL_*`; their sum is the
   connection budget (ADR 0019 §7).
3. `CouchCorner.Storage.CASAllocator` - reserves blocks of CAS tokens; a restart reserves a new
   block rather than reusing the unspent tail.
4. `CouchCorner.Auth.Supervisor` - the authentication rate limiter table. There is no credential
   cache: verifiers are read per authentication, so a rotated password takes effect on the next
   connection (ADR 0009).
5. `CouchCorner.Topology.Supervisor` - manifest and cluster-config caches, and the revision
   registry.
6. `CouchCorner.Storage.ExpirationWorker` - bounded physical expiry cleanup (`FOR UPDATE SKIP
   LOCKED`); logical expiry never depends on it. Disabled with `CC_EXPIRATION_ENABLED=false`.
7. **Seeding** (`CC_AUTO_SEED`), after storage is up and before any listener binds: the first
   administrator is created here, idempotently and race-tolerantly.
8. The **listeners** the configuration asks for, started individually: KV (`cc_kv_tls`,
   `cc_kv_plaintext`), SQL++ (`cc_query_tls`, `cc_query_plaintext`) and management
   (`cc_management_tls`, `cc_management_plaintext`). TLS only with a certificate and key,
   plaintext only with `CC_ALLOW_PLAINTEXT=true`, and a production start with no KV transport is
   refused rather than coming up unreachable.

Binding last is a promise to whoever watches a health probe: `200` on
`/couchcorner/v1/health` means storage answers *and* a listener is bound *and* seeding finished.

Nothing in the tree owns durable state. Restarting any process, or the whole gateway, loses only
caches; PostgreSQL remains authoritative.

Statements inside a transaction use the transaction's connection, never `Pools.query/4`. The
latter checks out a second connection from the same bounded pool, which is invisible in
sequential tests and deadlocks under concurrent writers.

## Request paths

### KV

```
socket bytes ──► cc_protocol.codec (incremental, bounded)
             ──► Session state machine (hello | auth | ready | closing)
             ──► cc_kv operation
             ──► cc_storage statement (single SQL statement, or transaction for subdoc)
             ──► cc_protocol.encode_response (standard or flexible framing)
```

Sessions process frames in order and pipeline responses. Each frame is handled synchronously
inside the session process up to the configured in-flight limit; above the limit the socket is
not read again until outstanding work drains. There is no shared global writer process, and no
GenServer per document.

### Query

```
POST /query/service
  ──► request validation (bounded body, allowed parameters)
  ──► cc_sqlpp.Lexer  (hand-written, total: :eof or a positioned error)
  ──► cc_sqlpp.Parser (recursive descent + Pratt)
  ──► cc_sqlpp.Semantic (namespaces, parameters, MISSING/NULL, authorisation)
  ──► cc_sqlpp.Compiler (parameterised SQL; identifiers from the catalog)
  ──► storage query pool, statement timeout, cancellation token
  ──► result shaping (jsonb rows to JSON values) ──► response encoder
```

PostgreSQL performs filtering, joins, grouping, ordering and aggregation; Elixir only shapes the
rows into JSON objects. Mutations are compiled to a `SELECT` of affected keys and then written
through `cc_kv`, so CAS allocation and the mutation journal keep one implementation.

A statement's result is materialised before it is encoded, so `LIMIT` is the only bound on how
many rows a client can ask for. A configurable memory quota for the query service is not yet
implemented; it is tracked with the operational work in L13 and is the reason the query endpoint
is not advertised as multi-tenant until it exists.

### Indexes

```
CREATE INDEX name ON keyspace (expr [ASC|DESC], ...) [WHERE condition]
  ──► cc_sqlpp.Parser                       (the statement is SQL++)
  ──► cc_sqlpp.Expressions                  (the same generator queries use)
  ──► cc_index.Definition                   (normalised form, physical name)
  ──► cc_index.Catalog                      (state: building -> online | failed)
  ──► per-partition CREATE INDEX CONCURRENTLY
  ──► CREATE INDEX ... ON ONLY parent  +  ALTER INDEX ... ATTACH PARTITION
```

The index manager is reached from the executor through `:cc_sqlpp, :index_manager`: the
dependency runs from `cc_index` to the compiler, never the other way, because an index expression
is a query expression and must be generated by the same code. See
`docs/decisions/0015-index-lifecycle.md`.

The partial index predicate is the collection id. Logical expiry stays in the query predicate,
because a partial index predicate must be immutable and `now()` is not.

### Offline migration

```
export   SELECT document_key, body_raw, datatype, flags, cas, expires_at
           ──► base64 keys and bodies, absolute ms expiry
           ──► NDJSON chunks + per-chunk SHA-256 in manifest.json

import   manifest ──► hash each chunk before writing it
              ──► one INSERT ... ON CONFLICT DO NOTHING per chunk
              ──► import.checkpoint after the chunk commits

verify   verify/1            hash every chunk
         verify_imported/2   hash every chunk, then compare each record with its document:
                             body SHA-256, datatype, flags, absolute expiry, counts
```

The import writes to `cc_data.documents` through the storage layer, not through `cc_kv`: an
imported document never had a mutation, so it gets no journal row, no sequence number, and a
freshly allocated CAS. Verification is per chunk so that memory is bounded by the chunk rather
than the collection. See `docs/decisions/0017-offline-export-format.md`.

## Storage model

One database, five schemas:

| Schema | Contents |
| --- | --- |
| `cc_catalog` | buckets, scopes, collections, manifests, index definitions |
| `cc_data` | documents (partitioned), mutation journal, counters metadata |
| `cc_security` | users, verifiers, roles, grants, audit log |
| `cc_migration` | jobs, checkpoints, verification runs, imported provenance |
| `cc_system` | CAS allocator, mutation sequences, schema migrations, gateway registry |

Documents keep both `body_raw` (byte-exact payload for KV fidelity) and `body_json` (queryable
representation). Both are written in one statement, so a reader can never observe them
disagreeing. Documents that are not valid JSON (binary values, counters) have `body_json` NULL
and are explicitly rejected by SQL++ predicates that require JSON.

`cc_data.documents` is `PARTITION BY HASH (collection_id, document_key)` with 16 partitions.
Logical vBuckets (1,024) are a protocol concern and never determine physical partitions.

## Consistency

- A mutation is acknowledged only after PostgreSQL reports `COMMIT`.
- CAS tokens come from a durable allocator that reserves blocks under a row lock; a gateway
  restart reserves a new block, so tokens are never reused. A restore safety epoch can be
  advanced by an operator (`CouchCorner.Storage.CASAllocator.advance_epoch/1`, through the
  release's `eval`; see `docs/runbooks/cas-epoch.md`) after restoring an older backup, which
  invalidates tokens issued by the lost timeline.
- Mutation sequences are allocated inside the mutating transaction under a per-vBucket row
  lock, so sequence order is consistent with commit order for that vBucket.
- Durability levels map to deployment profiles, not wishes. A level the deployment cannot
  honour returns `DURABILITY_IMPOSSIBLE`.

## Failure behaviour

| Failure | Behaviour |
| --- | --- |
| Session crash | Supervisor restarts; client reconnects; no durable state lost |
| Gateway kill during mutation | Either committed (with token) or not; no partial document |
| PostgreSQL connection loss | Bounded acquire and retry; `TMPFAIL` if exhausted before deadline |
| Expiration worker down | Reads still hide expired documents (logical expiry is in SQL) |
| Migration job crash | Restarts from the last durable checkpoint |
| Query timeout | PostgreSQL statement cancelled, resources released |

## Verification

Two independent layers check the same behaviour. `mix test` runs the Elixir unit, property and
integration suites and may use server internals. `conformance/` runs independently authored YAML
cases over the public binary protocol, implementing the wire format itself so that a framing bug
cannot cancel out between client and server. The conformance runner imports no server code
(checked in CI) and has its own oracle tests; a case that fails against the configured reference
is reported as a reference failure rather than a target defect (ADR 0012).

## Deliberate omissions

No distributed consensus, no independent cost-based optimiser, no document cache, no second
query language, no mandatory extension. See `docs/decisions/` for the reasoning and the
evidence each decision still needs.
