# ADR 0019: The release application is the deployment unit

- Status: accepted
- Date: 2026-03-04
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Layer: L13 (`:couchcorner` release application, deployment)

## Context

Every layer up to L12.5 was exercised through Mix — `mix cc.migrate`, `mix run
scripts/query_server.exs`, `mix test` — because that is how code gets written. Nothing in that
list is a deployment. An operator does not have a source checkout, a Mix installation, or an
Erlang toolchain on the host, and a container that needs a compiler to start is a container that
cannot be patched without one.

Two failures made this urgent rather than tidy. Starting two gateways against one fresh database
produced one gateway that booted and one that exited with "User application already exists",
because seeding raced and treated the loser as an error. And a gateway would bind its listeners
before seeding ran, so a client that arrived in the first hundred milliseconds got `401` from a
gateway that had just reported itself healthy.

At the same time, deployment questions - what address do listeners bind, what does `sslmode`
mean, what happens to the connection budget - had answers scattered across config defaults that
only made sense in a test.

## Decisions

### 1. One application, one supervision tree, no Mix at runtime

`:couchcorner` is the release application: `Pools`, `CASAllocator`, `Auth.Supervisor`,
`Topology.Supervisor`, the expiration worker and whichever listeners the configuration asks for.
It is the only thing a deployment starts, and it starts with no Mix, no `Mix.env()` and no
compiled configuration.

`Mix.env()` is still consulted, carefully and in one place, so that `mix test` does not need a
database: the test environment gets an inert supervisor unless `CC_START_TREE=true`. A production
release has no `Mix` module loaded at all, which is why the check is
`Code.ensure_loaded?(Mix) and Mix.env() == :test`.

### 2. Listeners bind last, after seeding

The order is migrations, storage, seeding, listeners. This is a promise made to whoever is
watching a health probe: green means the gateway can serve the credential the operator
configured, not merely that it is running. It also means a boot failure due to a missing
`CC_SEED_PASSWORD` happens before any port opens, so a half-configured gateway never enters a
load balancer.

### 3. Health is unauthenticated, terse, and about storage

`GET /couchcorner/v1/health` returns `{"status", "version"}`: `200` when the storage pool answers
`SELECT 1`, `503` when it does not. No credentials, no counts, no configuration — an orchestrator
should not have to hold a credential to ask whether a process is alive, and a probe response
should not be a data leak.

The rule that keeps this honest: the endpoint reports the *process's* ability to work, and never
invents operational statistics (ADR 0018 §4). If a dependency is down, it says `degraded`; it
does not say "healthy" and let the client discover otherwise.

### 4. Bind everything by default; advertise one name

`CC_BIND_ADDRESS` defaults to `0.0.0.0`, because a listener bound to loopback is unreachable
from outside the host and that is exactly the deployment containerisation is for.
`CC_ADVERTISED_HOST` is what clients are told to dial. They are different settings because they
answer different questions, and conflating them is how a cluster configuration ends up naming an
address that only the server can reach.

Known limitation, recorded rather than hidden: each gateway describes itself as the single node
in its cluster configuration, with the ports it was configured with. Behind a load balancer,
every gateway must therefore advertise the same reachable name and use the same service ports,
or clients get different answers depending on which gateway they bootstrapped from.

### 5. Seeding is idempotent, including under a race

`CC_AUTO_SEED` creates the first administrator from `CC_SEED_USERNAME`/`CC_SEED_PASSWORD`, and
refuses to start without the password rather than generating one and logging it. An existing user
is left alone unless `CC_SEED_ROTATE=true`. When two gateways race, the loser treats the unique
violation as success: the user exists, created from the same environment, which is the outcome the
cluster wanted.

### 6. `sslmode` means what libpq means, except that it never downgrades

* absent or `disable`: no TLS, so a server built with `ssl = off` still works;
* `require`: encrypted, certificate not verified — libpq semantics, and what RDS
  `rds.force_ssl` expects on the client side;
* `prefer`: treated as `require`. libpq falls back to plaintext; a silent fallback is how a
  connection meant to be encrypted ends up not encrypted, so this refuses instead;
* `verify-ca`: chain verified against `sslrootcert`, hostname not checked;
* `verify-full`: chain and hostname verified; the hostname is the one dialled, so a URL that
  dials an IP fails against a certificate that names a host — correctly.

A verifying mode without `sslrootcert` is a configuration error, not a silent downgrade to
`require`.

### 7. The connection budget is a setting with a name, not an emergent property

The four pools exist so that a long query cannot starve KV mutations (L2). The release makes the
budget explicit (`CC_POOL_*`), logs it at boot, and documents the arithmetic —
`gateways × budget + headroom ≤ max_connections`. The default is 60 per gateway, which is right
for one gateway against a normal PostgreSQL and wrong for six against a 1 GB RDS instance. Making
the number visible is cheaper than diagnosing `FATAL 53300` in production.

### 8. Metrics are not faked to look complete

9090 is advertised in `nodes`/`nodesExt` because real 7.6 nodes advertise it and a parser that
expects the key should not have to special-case us. Nothing listens there, no `cc_*` metric
family exists, and no document claims otherwise. `cc_telemetry` is roadmap L13 and lands when it
lands.

## Consequences

- The deployment story is one artefact (`_build/prod/rel/couchcorner`) plus one environment file,
  and both are documented in `docs/deployment.md` with the recipes that were actually run: RDS,
  RHEL 9, Ubuntu 24.04, Docker/Compose.
- Seeding and migration are safe to leave on for every boot. Rolling restarts and scaling out do
  not need a separate operator step, which is the point of `CC_AUTO_MIGRATE`/`CC_AUTO_SEED`
  existing at all.
- Two gateways on one host need distinct Erlang node names (`RELEASE_DISTRIBUTION=name`,
  `RELEASE_NODE`); the release's default short name rejects a host part containing a dot. This is
  documented rather than engineered away, because more hosts is the better answer.
- The test environment no longer starts the release tree, so `mix test --exclude integration`
  still runs on a machine with no PostgreSQL. Suites that need storage start the pools they need.
- A restore requires a manual CAS epoch advance through `bin/couchcorner eval`, because there is
  no operator CLI yet. That is a documented procedure (`docs/runbooks/cas-epoch.md`), not a
  hidden one, and it is refused while gateways are attached.
