# CouchCorner

Couchbase-compatible database server built on PostgreSQL.

CouchCorner lets applications that use Couchbase Server 7.6 keep their existing SDKs, data
model and SQL++ queries, while PostgreSQL provides storage, indexing, transactions and
durability.

```
Couchbase SDK  ──►  CouchCorner gateway (Elixir/OTP)  ──►  PostgreSQL 17
   (unmodified)      KV 11207 · query 18093 · mgmt 18091
```

## Status

CouchCorner is pre-1.0. The table below records what is implemented and measured, not what is
planned. It is updated with every release and mirrored in `docs/compatibility.md`.

| Area | State | Evidence |
| --- | --- | --- |
| Binary protocol codec: standard and flexible framing | Implemented | `apps/cc_protocol/test` (property tests) |
| KV listener and session: HELLO, SASL, bucket select, CRUD, counters, append, collections | Implemented | `apps/cc_protocol/test` (socket-level), conformance `protocol/` |
| Authentication: SCRAM-SHA-256/512, PLAIN over TLS; namespace-aware RBAC | Implemented | `apps/cc_auth/test`, conformance `protocol/` |
| KV operations: get, insert, upsert, replace, remove, touch, counters, append | Implemented | `apps/cc_kv/test`, conformance `kv/`, `counters/` |
| CAS, logical expiration, collections manifest | Implemented | conformance `cas/`, `expiration/` |
| Durability profiles, mutation journal, mutation tokens and `at_plus` visibility | Implemented in-process; tokens are not yet delivered to SDKs (the `seqno` HELLO feature is withheld) | `apps/cc_consistency/test`, `docs/decisions/0016` |
| Conformance harness: runner, self-tested oracle, isolation check | Implemented | `conformance/tests`, `conformance/tools` |
| Differential run against Couchbase 7.6 | Harness ready; no pinned reference in CI | `conformance/README.md`, SPECS section 30 |
| Official SDK bootstrap | Management bootstrap endpoints implemented and tested over HTTP; not yet exercised end to end with an official SDK | `apps/cc_management/test`, `docs/decisions/0018` |
| Subdocument single and multi-path | Implemented | `apps/cc_kv/test/couchcorner/kv/subdoc_test.exs`, conformance `subdocument/` |
| SQL++ lexer, parser, compiler, executor and `8093` query service | Implemented | `apps/cc_sqlpp/test`, conformance `query/` |
| Secondary indexes: catalog, build states, per-partition concurrent builds, index invariance | Implemented | `apps/cc_index/test`, conformance `index/` |
| Management API: `/pools`, bucket config, scopes, collections, node services; no statistics, rebalance or RBAC administration | Implemented | `apps/cc_management/test`, `docs/decisions/0018` |
| Offline migration: export, resumable import, file and imported-data verification | Implemented | `apps/cc_migration/test`, `docs/decisions/0017` |
| Assessor (static + workload qualification) | Not implemented | roadmap L12.5 |
| DCP consumer (online, shadow and reverse migration) | Not implemented | roadmap L12 extension |
| SDK transactions | Not implemented | excluded from the certified profile |
| Phoenix LiveView console | Not implemented | roadmap L13 |
| Active-active replication, mobile, analytics, FTS | Excluded | `docs/compatibility.md` |

No claim in this repository should be read as Couchbase certification. CouchCorner is an
independent implementation; see `SECURITY.md` and `docs/trademarks.md`.

## Quick start

```bash
# PostgreSQL 17 with a role that can create schemas
createdb couchcorner
export DATABASE_URL=postgres://couchcorner:couchcorner@127.0.0.1/couchcorner

mix deps.get
mix cc.migrate                 # apply storage schema
mix cc.seed                    # create the default bucket, scope, collection and app user
iex -S mix                     # boots the gateway (KV 11210/11207, query 8093, mgmt 8091)
```

Then, with an unmodified Couchbase SDK:

```python
from couchbase.cluster import Cluster
from couchbase.auth import PasswordAuthenticator
from couchbase.options import ClusterOptions

cluster = Cluster("couchbase://127.0.0.1",
                  ClusterOptions(PasswordAuthenticator("application", "password")))
collection = cluster.bucket("default").default_collection()
collection.upsert("customer-001", {"name": "Alice", "city": "Melbourne"})
print(collection.get("customer-001").content_as[dict])
```

Docker Compose, including a pinned reference Couchbase server for differential runs, lives in
`deployment/compose/`.

## Repository layout

```
apps/
  cc_core/         types, errors, configuration, hashing, time, bounded utilities
  cc_storage/      PostgreSQL schema, catalog, document storage, CAS and sequence allocation
  cc_topology/     vBucket map, cluster configuration revisions, manifests
  cc_auth/         SASL (SCRAM-SHA-256/512, PLAIN), users, RBAC
  cc_kv/           KV engine: documents, counters, expiration, subdocument planner
  cc_protocol/     binary codec (standard + flexible framing), listeners, sessions
  cc_sqlpp/        SQL++ lexer, parser, semantic analysis, compiler, executor, query HTTP
  cc_index/        index catalog, DDL generation, lifecycle
  cc_consistency/  mutation tokens, durability profiles, ambiguous-outcome handling
  cc_replication/  DCP producer/consumer, checkpoints
  cc_migration/    offline import, verification, planning
  cc_assessor/     static analysis, workload qualification, TCO model
  cc_management/   management REST API
  cc_telemetry/    telemetry events, Prometheus exposition, tracing hooks
  cc_cli/          `couchcorner` executable
  cc_web/          operations console
  couchcorner/     release application: supervision tree (`docs/architecture.md`)
conformance/       independently executable compatibility suite (see its README)
```

`conformance/` communicates with Couchbase and CouchCorner only through public interfaces and
imports no CouchCorner code. It is designed to be split into the separate
`couchcorner-conformance` repository; see `docs/decisions/0002-conformance-separation.md`.

## Development

```bash
mix test                 # unit + integration (integration requires DATABASE_URL)
mix test --exclude integration
mix format --check-formatted
make test-conformance    # YAML compatibility suites against a running target
```

The layer-by-layer build order, including what each layer had to prove before the next one
started, is recorded in `docs/roadmap.md`. Design decisions with their evidence are in
`docs/decisions/`.

## Licence

Apache 2.0. See `LICENSE`.
