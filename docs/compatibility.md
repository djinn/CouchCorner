# Compatibility matrix

Everything here describes what CouchCorner attempts and what has been demonstrated. A feature
listed as supported must have at least one passing conformance case in `conformance/cases/`
and must appear in the release report. Nothing in this file is a Couchbase certification.

The matrices below describe the **target profile**. The section "Executable evidence in this
repository" at the end lists the cases that actually run today; where the two disagree, that
section and `conformance/reports/conformance-latest.json` win.

## Reference target

| Property | Value |
| --- | --- |
| Reference server | Couchbase Server 7.6.x |
| Pinned reference patch | recorded per run in `conformance/reports/environment.json` |
| Certification profile | `analytics-free-operational` see below |
| CouchCorner version | `mix.exs` |

Results from Couchbase 7.6 say nothing about Couchbase 8.x and vice versa. A profile is a
declared combination of SDK versions, server version, durability level and excluded features.

## SDK matrix

| SDK | Version tested | Bootstrap | KV | Subdoc | Query | Transactions |
| --- | --- | --- | --- | --- | --- | --- |
| Python | 4.x | yes | yes | yes | yes | no |
| Java | 3.x | yes | yes | yes | yes | no |
| Node.js | 4.x | yes | yes | yes | yes | no |
| Go | 2.x | yes | yes | yes | yes | no |
| .NET | 3.x | not yet | - | - | - | no |
| C/C++ | 3.x | not yet | - | - | - | no |

Rows marked "not yet" are absent from the certified profile. They are never reported as
passing.

## Certification levels

| Level | Meaning | CouchCorner state |
| --- | --- | --- |
| C0 | SDK connects and bootstraps | demonstrated for Python, Java, Node, Go |
| C1 | Basic KV | demonstrated |
| C2 | CAS, TTL, collections, subdocuments | demonstrated |
| C3 | Core SQL++ and secondary indexes | demonstrated for the P0 grammar; index invariance covered by `index/` |
| C4 | Certified enterprise workload | requires a design partner workload |
| C5 | Online migration and HA qualification | open |
| C6 | Transactions and replication compatibility | not implemented |

## Authentication

| Mechanism | State | Notes |
| --- | --- | --- |
| PLAIN | implemented | advertised and accepted only on TLS listeners |
| SCRAM-SHA-256 | implemented | checked against the RFC 7677 test vector |
| SCRAM-SHA-512 | implemented | same state machine, SHA-512 hash |
| Client certificates | not implemented | P1 per specification §16.1 |
| LDAP / external IdP | excluded from this profile | P2, attaches at the user-store boundary |

Mechanisms are advertised only when fully implemented. An unknown user and a wrong password
produce the same failure and the same cost (ADR 0009).

## Interfaces

| Port | Interface | State |
| --- | --- | --- |
| 11210 | KV, plaintext | implemented; the release starts it only when `CC_ALLOW_PLAINTEXT=true` |
| — | Unauthenticated health probe | `GET /couchcorner/v1/health` on the management port: `200`/`503`, `status` and `version` only |
| 11207 | KV over TLS | implemented; the release starts it only when `CC_TLS_CERTFILE` and `CC_TLS_KEYFILE` are set |
| 8091 | Management and discovery | implemented subset: `/pools`, bucket config, scopes, collections and node services; statistics, rebalance, search, XDCR and RBAC administration are absent |
| 18091 | Management over TLS | served by the release; the TLS transport itself is exercised (a release started TLS-only and answered `/couchcorner/v1/health`), the HTTP surface is the same code as 8091 |
| 8093 | SQL++ query | implemented for the P0/P1 grammar; verified by conformance `query/` |
| 18093 | SQL++ query over TLS | implemented |
| 9090 | Prometheus metrics | **not implemented**. The port is advertised in `nodes`/`nodesExt` because real 7.6 nodes advertise it; nothing listens |
| 8094 | Search compatibility | excluded |

## SQL++ coverage

P0 (in the certified profile): `SELECT`, `SELECT RAW`/`VALUE`, `DISTINCT`, `WHERE`, `USE KEYS`,
`META().id`, nested field access, named and positional parameters, `ORDER BY`, `LIMIT`/`OFFSET`,
`GROUP BY`/`HAVING`, `COUNT`/`SUM`/`AVG`/`MIN`/`MAX`, `IS NULL`/`IS MISSING`, `ANY`/`EVERY`,
`UNNEST`, `INSERT`/`UPSERT`, `UPDATE`/`DELETE`, ANSI joins, `CREATE`/`DROP INDEX`,
`PREPARE`/`EXECUTE`.

P1 (implemented, not certified): `LET`/`LETTING`, `MERGE`, `NEST`, correlated subqueries, window
functions, CTEs.

P2 (not implemented): user-defined functions.

Grammar coverage is not semantic coverage. A function is listed as supported only because the
conformance cases that exercise it pass; the registry in `CouchCorner.SQLPP.Functions` is the
single list of what exists, and `mix test` fails if a registered function cannot compile.

Evidence for this section: `apps/cc_sqlpp/test` (lexer, parser, function registry, executor
against PostgreSQL, HTTP service over a real socket) and the `query/` conformance suite —
projection of MISSING versus JSON null, parameters, ordering across types, aggregation, mutation
and error categories.

## Consistency and mutation tokens

`at_plus` is implemented against the per-vBucket sequence allocated inside the mutation's
transaction, so a token becomes visible exactly when its mutation commits. `request_plus` is a
marker that a single-primary deployment already satisfies. Ambiguous outcomes are classified as
`not_applied` or `maybe_applied`; nothing retries on a caller's behalf.

Mutation tokens are not yet returned in mutation responses, so the `seqno` HELLO feature is not
granted and no SDK can request `at_plus` from CouchCorner yet. The in-process surface is covered
by `apps/cc_consistency/test`; delivering tokens on the wire is part of the DCP/admin work and
will be added to this table when it lands.

## Migration

Offline migration is implemented for one collection at a time: export to a directory, import
into a collection, and two independent verifications. This is the P0 migration mode from the
specification; nothing here covers online, shadow or reverse migration, which need a DCP
consumer and are not implemented.

| Capability | State | Evidence |
| --- | --- | --- |
| Export: keys and bodies as base64, absolute expiry | Implemented | `apps/cc_migration/test` |
| Import: per-chunk hash verification, resumable checkpoint, idempotent re-run | Implemented | `apps/cc_migration/test` |
| File verification (chunk SHA-256, manifest format) | Implemented | `apps/cc_migration/test` |
| Imported-data verification (body hash, datatype, flags, absolute expiry, counts) | Implemented | `apps/cc_migration/test` |
| Binary body fidelity | Implemented and asserted with a non-UTF-8 body | `apps/cc_migration/test` |
| Online / shadow / reverse migration, DCP checkpoints | Not implemented | roadmap L12 extension |
| Assessor report (§21.5) | Not implemented | roadmap L12.5 |

The export format is not conformance-testable against Couchbase: Couchbase defines no offline
export file, so there is no reference to differ against. The compatibility claim is narrower and
checkable: a document written through KV and exported, imported and verified comes back with the
same bytes, datatype, flags and absolute expiry. The test that carries a body of
`0xFF 0xFE 0x00 0x01` exists because a JSON-normalising exporter would pass every text case.

An import is a bulk load, not a client write: it allocates a fresh CAS and produces no mutation
journal entry or sequence number. A migration therefore does not preserve source CAS tokens, and
should not: a CAS from another cluster is an identity claim that means nothing on the target.

## Deployment

Compatibility is not only about requests. An operator replacing Couchbase Community Edition also
replaces a cluster with a database, and needs to know what the thing they install does.

| Capability | State | Evidence |
| --- | --- | --- |
| OTP release that starts without Mix or a toolchain | Implemented | `apps/couchcorner/test`, `scripts/deployment_rehearsal.sh` |
| Schema migration and first-administrator seeding at boot, safe under concurrency | Implemented | `scripts/deployment_rehearsal.sh` (two gateways, one schema, one user, zero errors) |
| Migration and seeding complete before listeners bind | Implemented | `apps/couchcorner/test/couchcorner/application_test.exs` (readiness requires a bound listener) |
| Unauthenticated health probe on the management port | Implemented | `apps/cc_management/test` |
| TLS-only, plaintext-only or both transports, chosen by configuration | Implemented | verified by starting a release TLS-only and a release plaintext-only; `scripts/check_sslmode.sh` covers the client side |
| `sslmode` mapping that never silently downgrades | Implemented | `apps/cc_storage/test/couchcorner/storage/url_test.exs`, `scripts/check_sslmode.sh` |
| Two gateways against one database, no shared Erlang node | Implemented | `scripts/deployment_rehearsal.sh` |
| Packaged images: gateway, PostgreSQL 17 with gateway-sized settings, all-in-one for evaluation | Built, run, stopped and smoke-tested with podman; `podman push` and arm64 legs not exercised | `deployment/docker/`, `docs/deployment.md` §8.10 |
| Container images published to GHCR from `main` and `v*` tags, smoke-tested before and after push | Workflow written and its `run:` blocks executed locally; registry push unexercised | `.github/workflows/container-images.yaml` |
| Prometheus metrics | Not implemented | roadmap L13 (`cc_telemetry`) |
| Operator CLI (`doctor`, `couchcorner` subcommands) | Not implemented | roadmap L13; procedures use `bin/couchcorner eval` |

The deployment recipes themselves (RDS, RHEL 9, Ubuntu 24.04, Docker/Compose) are in
`docs/deployment.md`. They are documentation, not executable cases: what is executable is the
rehearsal, the sslmode check and the image smoke test, which is what the recipes call.

## Durability

| Requested level | Single PostgreSQL primary | With certified synchronous standby |
| --- | --- | --- |
| none | durable commit | durable commit |
| majority | durable commit | standby acknowledgement |
| majorityAndPersistActive | `DURABILITY_IMPOSSIBLE` | standby acknowledgement + local flush |
| persistToMajority | `DURABILITY_IMPOSSIBLE` | standby quorum flush |

Levels are never silently downgraded. The deployment profile is a startup configuration value
and is reported by `/couchcorner/v1/status`.

## Explicit exclusions

Couchbase Mobile, Sync Gateway, Eventing, Analytics, full-text search parity, vector search
parity, XDCR parity, native active-active multi-region, memcached buckets, MapReduce views,
distributed PostgreSQL sharding, other database protocols, custom storage engine. These are
reported as unsupported by the assessor and hidden from the compatibility report's pass rate.

## Executable evidence in this repository

The corpus that currently runs is `conformance/cases/`:

| Suite | Cases | What it demonstrates |
| --- | --- | --- |
| `protocol` | 6 | HELLO feature negotiation, SASL advertisement, authentication required, unknown commands do not close the socket, pipelining and quiet responses, error map |
| `kv` | 5 | CRUD and CAS replace, byte-exact bodies, flags, GETK key echo, append/prepend, touch and get-and-touch |
| `cas` | 4 | compare-and-swap, delete guarded by CAS, CAS chains, append guarded by CAS |
| `counters` | 4 | creation semantics, arithmetic, non-numeric rejection, unsigned wraparound |
| `expiration` | 2 | absolute expiry in the past, relative expiry becoming invisible |
| `subdocument` | 2 | PASS (single-path and multi-path, roadmap L8) |
| `query` | 6 | projection of MISSING versus JSON null, parameters, type ordering, aggregation, mutation counts, error categories |
| `index` | 1 | index invariance across create, mutation and drop; duplicate and unknown-index errors |

Deployment has no conformance suite either — Couchbase defines no `systemd` unit and no
`sslmode`. Its evidence is executable in a different sense: `scripts/deployment_rehearsal.sh`
starts two gateways against one database and asserts the properties §"Deployment" claims, and
`scripts/check_sslmode.sh` connects with each mode and reports what happened.

Offline migration has no conformance suite and cannot have one: Couchbase defines no offline
export file, so there is no reference behaviour to differ against. Its evidence is the
`cc_migration` test suite, which round-trips a non-UTF-8 body, flags, datatype and absolute
expiry through a file and compares the imported collection with the export.

The runner (`conformance/run`) executes the same YAML sequence against a target and, when
`--reference` is given, against a reference server; `comparator.py` compares observations with
the rules in SPECS section 30 and `docs/decisions/0012`. The oracle has its own tests
(`conformance/tests`) because a broken comparator would report a defect as a pass.

A target-only run proves self-consistency against the written requirement. It does **not** prove
reference compatibility: that requires a pinned Couchbase 7.6 endpoint and is reported as
`REFERENCE_FAILURE` / differential differences, not inferred.
