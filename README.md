# CouchCorner

Couchbase-compatible database server built on PostgreSQL.

CouchCorner lets an application written for Couchbase Server 7.6 keep its data model, its
binary-protocol clients and its SQL++ queries, while PostgreSQL provides storage, indexing,
transactions and durability.

```
Couchbase SDK  ──►  CouchCorner gateway (Elixir/OTP)  ──►  PostgreSQL 17
   (unmodified)      KV 11207 · query 18093 · mgmt 18091
```

## Running it

**[docs/deployment.md](docs/deployment.md) is the deployment guide**, and it is the document to
read first if you are moving an application off Couchbase Community Edition. It covers, with the
commands that were actually run:

* **Amazon RDS for PostgreSQL** — parameter groups, `rds.force_ssl`, the CA bundle and the
  `sslmode` that verifies it;
* **PostgreSQL 17 on Red Hat Enterprise Linux 9** — PGDG, `pg_hba`, firewalld, SELinux, a systemd
  unit;
* **PostgreSQL 17 on Ubuntu 24.04** — the same shape, with the paths that distribution uses;
* **Docker and Compose** — the release image, one gateway, or PostgreSQL and the gateway together;
* **cutting over from Couchbase** — `cbexport`, `scripts/import_docs.py`, a write-freeze
  runbook, and an honest list of what does not survive the move.

The fastest look at a working deployment:

```bash
docker compose -f deployment/compose/compose.yaml up -d --build
curl -fsS http://127.0.0.1:8091/couchcorner/v1/health
# {"status":"ok","version":"7.6.0"}
```

A deployment is two things: this release and a PostgreSQL database. There is no other state.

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
| Release application: OTP release, migrations and seeding before listeners, unauthenticated health probe, TLS-or-plaintext transport selection | Implemented | `apps/couchcorner/test`, `scripts/deployment_rehearsal.sh`, `docs/decisions/0019` |
| Deployment recipes: RDS, PostgreSQL 17 on RHEL 9, PostgreSQL 17 on Ubuntu 24.04, Docker/Compose | Documented and rehearsed | `docs/deployment.md`, `deployment/` |
| Packaged images: gateway, PostgreSQL, all-in-one; built and published with podman | Built, run, stopped and smoke-tested here; push and arm64 legs unexercised | `deployment/docker/`, `.github/workflows/container-images.yaml`, `docs/deployment.md` §8.10 |
| Prometheus metrics on 9090 | Advertised, not implemented | roadmap L13 |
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
CC_SEED_PASSWORD='change-me' mix cc.seed   # default keyspace + one administrator
iex -S mix                     # boots the gateway (KV 11210/11207, query 8093, mgmt 8091)
```

Without `CC_SEED_PASSWORD`, `mix cc.seed` generates a password and prints it once. Pick one, or
use `CC_AUTO_SEED` in a container; see `docs/deployment.md` §2.5.

An application keeps its connection string (`couchbase://host` for KV, `http://host:8093` for
SQL++), its data model and its queries. What is verified end to end today is the wire, not the
SDK: this is the conformance suite's own client, which shares no code with the server.

```python
import sys; sys.path.insert(0, "conformance")
import memcached

kv = memcached.connect("127.0.0.1", 11210, "application", "change-me", "default")
kv.set(b"customer-001", b'{"name":"Alice","city":"Melbourne"}', flags=0, expiry=0)
print(kv.get(b"customer-001").value)
# b'{"name":"Alice","city":"Melbourne"}'
```

An official SDK bootstraps through the management endpoint, which is implemented
(`docs/decisions/0018.md`); the Python SDK build available while writing this aborts in its own
connection-string parser before it opens a socket, so the SDK path is an open item rather than a
claim. `docs/compatibility.md` says exactly which parts of the interface are measured.

Docker Compose, including a pinned reference Couchbase server for differential runs, lives in
`deployment/compose/`; the deployment guide walks through it in §6.

Three container images are defined in `deployment/docker/`: the gateway (`Dockerfile`), PostgreSQL
17 with the storage settings a gateway wants (`postgres.Dockerfile`), and both in one container for
evaluation (`allinone.Dockerfile`). `.github/workflows/container-images.yaml` builds all three
with podman, smoke-tests each one against a real client, and publishes them to
`ghcr.io/<owner>/<repository>[-postgres|-allinone]`; §6.1–§6.3 and §8.10 of the deployment guide
say what each image is and what has been proven about it.

```bash
# build none of it: run the evaluation image
podman run -d --name cc-eval -v cc-eval-data:/var/lib/postgresql/data \
  -e POSTGRES_PASSWORD=eval -e CC_SEED_PASSWORD=eval \
  -p 11210:11210 -p 8091:8091 -p 8093:8093 ghcr.io/OWNER/couchcorner-allinone:0.13.0
curl -fsS http://127.0.0.1:8091/couchcorner/v1/health
```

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
