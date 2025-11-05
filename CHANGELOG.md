# Changelog

All notable changes to CouchCorner are recorded here. The format follows Keep a Changelog and
the project uses semantic versioning once a compatibility profile is certified.

Dates are the date the change landed on `main`, not the date of the first draft.

## Unreleased — 1.0.0-rc1

### Added
- `conformance`: an independently executable runner for the canonical YAML case format, a
  differential comparator with CAS-token normalisation, per-failure reproduction artifacts, an
  isolation check and 21 executable cases across protocol, KV, CAS, counters and expiration.
  The oracle, comparator and corpus are covered by 25 self-tests that run before every
  compatibility run.
- `cc_kv`: the subdocument engine — strict path parser (backtick quoting, array indices,
  byte/depth/index limits), lookups (`GET`, `EXISTS`, `GET_COUNT`), dictionary and array
  mutations with `MKDIR_P`, counters, and all-or-nothing multi-path mutation returning the
  failing index. Wired into the session for opcodes `0xC5`-`0xD2`, with two executable
  conformance cases replacing the earlier declared-`UNSUPPORTED` stub.
- `mix cc.seed` creates or rotates the administrative user without accepting a password on the
  command line.
- `scripts/kv_server.exs` starts the development KV endpoint used by the conformance suite.

- `cc_sqlpp`: SQL++ lexer, recursive-descent parser, semantic resolver, compiler to parameterised
  PostgreSQL SQL, function registry and executor. `SELECT`/`RAW`/`VALUE`/`DISTINCT`, `FROM` with
  keyspaces, `UNNEST`, joins, `NEST`, subqueries and `LET`, `WHERE`, `GROUP BY`/`LETTING`/
  `HAVING`, `ORDER BY`, `LIMIT`/`OFFSET`, `USE KEYS`, `INSERT`/`UPSERT` (one or several
  `VALUES` rows), `UPDATE`/`UNSET`/`DELETE`, `CREATE`/`DROP INDEX`, `PREPARE`/`EXECUTE`/
  `EXPLAIN` and `WITH`. MISSING is carried as SQL NULL and JSON null as `jsonb` `'null'`;
  the SQL++ type order is defined once in `Functions.sort_terms/1` and shared by `ORDER BY`,
  `MIN`/`MAX` and range comparisons.
- `cc_sqlpp`: the query service on `8093` (and `18093` over TLS) — `POST`/`GET /query/service`
  with form-encoded or JSON bodies, HTTP Basic authentication, `statement`, `args` (array,
  object or JSON string), `timeout` in Couchbase duration syntax, `readonly`, `query_context`,
  `client_context_id` and metrics. Prepared statements are cached by a bounded, expiring store
  that keeps syntax and keyspaces, never a privilege.
- `cc_core`: `CouchCorner.Core.HTTP`, a small HTTP/1.1 implementation for the gateway —
  case-insensitive headers, `Content-Length` as the authority, chunked bodies refused,
  keep-alive and a correct `Content-Length` on every response.
- `conformance`: a `query` operation with an independent standard-library HTTP client
  (`conformance/query.py`), `expect_results`, `expect_result_count`, `expect_mutation_count` and
  `expect_error_code`, and six executable query cases covering projection of MISSING versus
  null, parameters, ordering across types, aggregation, mutation and error categories.

### Fixed
- SCRAM authentication now returns the server-final signature (`v=...`). Without it every
  conforming SCRAM client rejects the authentication; the Elixir test client had not verified
  the signature, so the unit suite could not see the omission.
- APPEND and PREPEND now enforce the CAS carried on the wire, in both the session and the
  storage statement. A stale append returns `CAS_MISMATCH` and leaves the document unchanged.
- Catalog writes use the transaction's connection instead of checking out a second connection
  from the same pool, removing a deadlock path under concurrent catalog changes.

### Added
- `cc_sqlpp`: `MERGE`, `NEST`, correlated subqueries and `LET`/`LETTING` in the compiler
  (grammar and translation only; not part of the certified profile until differential evidence
  exists for each construct).
- `cc_management`: `/couchcorner/v1/compatibility` exposes the machine-readable support matrix
  so the console and the assessor read the same registry.

### Changed
- Durability level `persistToMajority` now reports `DURABILITY_IMPOSSIBLE` unless the
  deployment profile declares a synchronous standby. Previously it degraded silently to
  `majority`, which violated the "never advertise unsupported guarantees" invariant.

### Fixed
- Subdocument `ARRAY_ADD_UNIQUE` on a path whose parent is missing now returns
  `SUBDOC_PATH_NOT_FOUND` instead of creating an empty array.
- Expiration worker no longer deletes documents that were touched between the batch snapshot
  and the delete statement (compare-and-delete on `expires_at`).

## 0.4.0 — 2025-10-20

### Added
- Collections: scope/collection catalog, manifest revisions, collection ID resolution, path
  based keys (`collection/key`) and `SELECT_BUCKET` semantics.
- Counters with unsigned 64-bit semantics, overflow/underflow classification and atomic
  increment across gateways.
- Expiration engine: relative/absolute expiry, bucket and collection TTL ceilings, logical
  expiry on read, bounded physical cleanup.

## 0.3.0 — 2025-09-30

### Added
- `cc_auth`: SCRAM-SHA-256 and SCRAM-SHA-512 server, PLAIN over TLS, salted verifiers,
  authentication rate limiting, RBAC resolution at cluster/bucket/scope/collection level.
- Durable CAS allocation with block reservation and restore-safe epochs.

### Fixed
- A `REPLACE` that lost a CAS race could return `KEY_ENOENT`; classification is now decided in
  the same statement as the mutation.

## 0.2.0 — 2025-06-17

### Added
- PostgreSQL storage: catalog, documents table (raw + JSONB), 16 hash partitions, mutation
  journal, expiration indexes.
- KV operations with correct physical/logical expiry handling, including insert over a
  physically present but expired document.
- Ranch listener, HELLO negotiation, SASL, `SELECT_BUCKET`, GET/SET/ADD/REPLACE/DELETE, NOOP,
  VERSION, GET_ERROR_MAP.
- Python SDK CRUD through CouchCorner recorded as the first architectural milestone.

## 0.1.0 — 2024-08-14

### Added
- Repository, specification, conformance-first engineering rules and the canonical YAML test
  format.
- `cc_core`: configuration with unknown-field rejection, error catalogue with protocol and
  HTTP mappings, vBucket hashing, deadlines, redaction.
- Protocol fixture corpus and property tests for frame round-tripping and fragmentation.

### Notes
- First commit was the specification, not code. The conformance suite was required to run
  against a pinned reference server before the first production feature was written.

## Planned releases

The blocks below were written when the layers were scoped, and they are kept as the intended
contents of each release. They move up into the released history as the layer closes with
executable evidence; a claim here is not a claim about `main`.

### 0.9.0 (planned)

### Added
- `cc_migration`: offline export/import with partitioned SHA-256 verification, durable
  checkpoints and restart. `couchcorner migrate plan|start|status|verify`.
- `cc_assessor`: static analysis for Java, Python, Node/TypeScript, Go and C#, workload
  qualification and the readiness report schema from the specification.
- `cc_cli`: single executable covering server, assessment, translation, migration,
  compatibility and benchmark commands with documented exit codes.

### Changed
- The conformance suite moved to a standalone layout with no compile-time dependency on the
  umbrella. `sources.lock.yaml` now pins the evaluated SDK commits.

### 0.8.0 (planned)

### Added
- `cc_index`: index catalog, SQL++ `CREATE INDEX`/`DROP INDEX`, expression generation shared
  with the query compiler, and index-invariance conformance runs.
- `cc_consistency`: durable mutation tokens (bucket, vBucket, vBucket UUID, sequence),
  request-plus/at-plus visibility and ambiguous-outcome classification.
- `cc_telemetry`: Prometheus exposition at `:9090/metrics`, including the query latency
  decomposition (parse, compile, acquire, execute, encode).

### Fixed
- Prepared statement cache is now keyed by namespace and role set, closing a privilege
  escalation path where a plan compiled under one collection grant was reused under another.

### 0.7.0 (planned)

### Added
- `cc_protocol`: flexible framing (magic `0x08`/`0x18`), framing extras (barrier, durability
  requirement, impersonation), response framing extras for server duration.
- Durability levels on writes; unsupported levels fail explicitly.
- `GET_CLUSTER_CONFIG`, `GET_ERROR_MAP`, `GET_COLLECTIONS_MANIFEST`, `COLLECTIONS_GET_CID`,
  `GET_RANDOM_KEY`, `OBSERVE_SEQNO`.

### Changed
- Frame decoding is incremental and bounded per connection; a malformed body length tears down
  only the offending connection.

### 0.6.0 (planned)

### Added
- `cc_sqlpp`: SQL++ parser (recursive descent with a Pratt expression parser), semantic
  resolver, MISSING/NULL type discipline and compiler to parameterised PostgreSQL SQL.
- Query service on `8093` (`POST /query/service`) with prepared statements, named/positional
  parameters, `query_context`, timeouts and cancellation.
- `cc_management`: `/pools`, `/pools/default`, bucket and collection manifests, scope and
  collection management, RBAC endpoints, index metadata.

### Fixed
- `IS MISSING` no longer compiles to `IS NULL`; the compiler emits a presence predicate.

### 0.5.0 (planned)

### Added
- Subdocument engine: get, exists, get_count, dict add/upsert, replace, remove, array push
  first/last, array insert, array add unique, counter, multi-path lookup and mutation.
- Subdocument paths with escaped identifiers, array indices and validation.
- Atomic multi-path mutation under a single row lock.
