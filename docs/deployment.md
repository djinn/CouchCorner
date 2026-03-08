# Deploying CouchCorner

This is the guide for running CouchCorner where you already run things: on a PostgreSQL you
own — Amazon RDS, a PostgreSQL 17 host on Red Hat Enterprise Linux, one on Ubuntu, or a compose
file on a laptop — and then moving an application off Couchbase Community Edition onto it.

It is written for the person who has been asked "can we get off Couchbase?" and needs to know
what the answer costs. Where CouchCorner cannot do something, this document says so in the same
paragraph as what it can do. Where a claim was measured, the command that measures it is here
too, so you can re-run it on your own hardware instead of trusting mine.

| If you want to | Read |
| --- | --- |
| Understand what you are deploying | [§1](#1-what-you-are-deploying) |
| Decide the five things that are hard to change later | [§2](#2-five-decisions-to-make-before-you-start) |
| Run on Amazon RDS | [§3](#3-recipe-a--amazon-rds-for-postgresql) |
| Run on PostgreSQL 17 on RHEL 9 | [§4](#4-recipe-b--postgresql-17-on-red-hat-enterprise-linux-9) |
| Run on PostgreSQL 17 on Ubuntu 24.04 | [§5](#5-recipe-c--postgresql-17-on-ubuntu-2404) |
| Run in Docker, or from a published image | [§6](#6-recipe-d--docker-and-compose) |
| Move an application off Couchbase Community Edition | [§7](#7-moving-an-application-off-couchbase-community-edition) |
| Prove the deployment works | [§8](#8-proving-the-deployment-works) |
| Operate it afterwards | [§9](#9-operating-it) |
| Read the failure modes | [§10](#10-failure-modes) |
| Know what is missing | [§11](#11-what-is-not-in-this-release) |
| Fix a specific error | [§12](#12-troubleshooting) |

Everything here assumes release `0.13.0`. `docs/operations.md` is the short reference; this
document is the long one.

### The five-minute version

If you want to see whether this is worth reading the rest of, run it on a laptop:

```bash
docker compose -f deployment/compose/compose.yaml up -d --build
curl -fsS http://127.0.0.1:8091/couchcorner/v1/health
# {"status":"ok","version":"7.6.0"}
curl -fsS -u application:password http://127.0.0.1:8091/pools/default/buckets/default
# {"name":"default","bucketCapabilities":["collections",...],"vBucketServerMap":{...1024 entries...}}
```

That is PostgreSQL 17, one gateway, migrations applied, an administrator created and all three
protocols listening — the same process shape as the RDS and VM recipes below, with the TLS and
the sizing taken out. `make deployment-rehearsal` goes further and starts two of them against one
database; §8 explains what each command proves.

To move real data, read §7. To run this where your PostgreSQL already lives, read the recipe that
matches it.

---

## 1. What you are deploying

CouchCorner is a gateway, not a database. Storage, transactions, durability, backup and
replication are PostgreSQL's, and you operate PostgreSQL the way you already do. The gateway is
a stateless Elixir/OTP process that speaks the Couchbase binary protocol and the SQL++ HTTP API
and translates them into SQL.

```
   Couchbase SDK / N1QL client                your existing PostgreSQL operations
              │                                        │
              ▼                                        ▼
   ┌──────────────────────┐    PostgreSQL wire    ┌──────────────────────┐
   │  CouchCorner gateway │ ────────────────────► │  PostgreSQL 17       │
   │  (one or more)       │   four pools, TLS     │  primary + standby   │
   └──────────────────────┘                       └──────────────────────┘
        KV   11210 / 11207 (TLS)
        query 8093 / 18093 (TLS)
        mgmt  8091 / 18091 (TLS)
```

Three consequences shape every recipe below:

1. **The gateway holds no state worth backing up.** Lose every gateway and you have lost
   nothing but availability; start them again and they read the same PostgreSQL. Backup,
   PITR, failover and capacity planning are PostgreSQL problems.
2. **The gateway is cumulative load on PostgreSQL.** Each gateway opens
   `CC_POOL_KV + CC_POOL_QUERY + CC_POOL_ADMIN + CC_POOL_MIGRATION` connections — 60 by default.
   This is the single most common way to get a CouchCorner deployment wrong; see
   [§2.2](#22-the-connection-budget).
3. **A gateway that cannot reach PostgreSQL is a failed gateway, not a degraded one.** It stops
   answering the health probe rather than serving stale or partial answers, so a load balancer
   removes it instead of a client discovering the problem.

### 1.1 Ports

| Port | Plaintext | TLS | Service |
| --- | --- | --- | --- |
| KV (memcached binary protocol) | 11210 | 11207 | SDK data path: get/upsert/counter/subdoc |
| SQL++ query | 8093 | 18093 | `POST /query/service`, `cbq`, SDK query |
| Management / bootstrap | 8091 | 18091 | `/pools`, bucket config, scopes, collections, health |
| Metrics | — | — | 9090 is *advertised* in the cluster configuration and **not served**; see §11 |

TLS listeners exist only when `CC_TLS_CERTFILE` and `CC_TLS_KEYFILE` are both set. Plaintext
listeners exist only when `CC_ALLOW_PLAINTEXT=true`. A production start with no KV transport at
all is refused at boot rather than coming up unreachable.

### 1.2 What a gateway needs

| Requirement | Detail |
| --- | --- |
| PostgreSQL | 17 or later. No extensions, no superuser, no event triggers: the schema creates five schemas (`cc_catalog`, `cc_data`, `cc_security`, `cc_migration`, `cc_system`) and plain tables, indexes and SQL functions. |
| A database | Owned by a role the gateway can log in as. The role needs `CREATE` on that database for the first migration, nothing cluster-wide. |
| Network | Outbound TCP to PostgreSQL. Inbound on whichever gateway ports you publish. |
| Clock | NTP-synced. TTLs and expiry are absolute times; a skewed clock expires documents early or late. |
| Memory | 100–120 MB resident per gateway on an empty database; the workload in §8.5 held 110 MB while serving 20,000 documents. Size the host for the queries, not for the idle number. |
| Filesystem | Write access to the release's own `tmp` directory only. No data directory. |

### 1.3 What is in the repository

| Path | Use |
| --- | --- |
| `deployment/docker/Dockerfile` | Multi-stage build producing the gateway image (§6.1) |
| `deployment/docker/postgres.Dockerfile` | PostgreSQL 17 with the gateway-sized storage settings (§6.1, §6.5) |
| `deployment/docker/allinone.Dockerfile` | Gateway and PostgreSQL in one container, for evaluation (§6.6) |
| `deployment/docker/smoke-test.sh` | Starts a packaged image and proves it serves a client (§6.10, §8.10) |
| `deployment/compose/compose.yaml` | PostgreSQL 17 + gateway, optional Couchbase reference and chaos profiles (§6.7) |
| `deployment/systemd/couchcorner.service` | systemd unit for a VM install (§4.5, §5.5) |
| `deployment/systemd/couchcorner.env.example` | Annotated environment file, every setting explained |
| `deployment/postgres/99-couchcorner.conf` | PostgreSQL tuning drop-in for a host (§3.4, §4.3, §5.3) |
| `deployment/postgres/00-couchcorner-container.conf` | The same, sized for a container (§6.1) |
| `scripts/import_docs.py` | `cbexport` JSON Lines → CouchCorner importer (§7.4) |
| `scripts/deployment_rehearsal.sh` | Two gateways, one database, end-to-end (§8.6) |
| `scripts/check_sslmode.sh` | Proves what each `sslmode` actually does (§8.4) |
| `scripts/synthetic_workload.py` | Application-shaped load against a running deployment (§8.5) |

---

## 2. Five decisions to make before you start

### 2.1 Where PostgreSQL lives, and whether it is one server

CouchCorner does not care. A single `DATABASE_URL` is the whole configuration surface, and
whether that points at RDS, a local cluster or a Patroni pair is invisible to the gateway. What
the gateway *does* rely on is that the primary's committed transactions are durable — that is
what its `single-primary` durability profile promises. Asynchronous replication is a
PostgreSQL-level risk you accept and document, not something the gateway can compensate for.

### 2.2 The connection budget

Per gateway, with the defaults:

```
kv 32 + query 16 + admin 4 + migration 8 = 60 connections
```

Budget the database, not the gateway:

```
gateways × (CC_POOL_KV + CC_POOL_QUERY + CC_POOL_ADMIN + CC_POOL_MIGRATION)
  + operator sessions (psql, pg_dump, monitoring)
  + at least 10 idle connections of headroom
  ≤ max_connections
```

Worked examples, using the default 60:

| Database size | Typical `max_connections` | Gateways that fit, with headroom |
| --- | --- | --- |
| RDS `db.t4g.micro`, 1 GB | ~112 | 1 (use smaller pools for a second) |
| RDS `db.t4g.medium`, 4 GB | ~450 | 6 |
| RDS `db.r7g.large`, 16 GB | ~1,800 | 25+ |
| Self-hosted, 8 GB, `max_connections = 300` | 300 | 4 |

Three ways to spend it: fewer gateways with smaller pools, more PostgreSQL memory, or a pooler.
A pooler is the wrong first answer here — see §3.6 and §12.

Sizing guidance that matters more than the count:

* `kv` is the pool under the most concurrency. It is synchronous with client requests; a write
  that cannot get a connection has not happened yet.
* `query` bounds concurrent SQL++ statements, each of which may hold a connection for the length
  of the query.
* `admin` serves authentication, catalog lookups and management requests. Do not set it to 1: a
  slow catalog read would block authentication.
* `migration` is used only by the offline export/import path. It can be small.

### 2.3 Transport: TLS or plaintext

Set `CC_TLS_CERTFILE` and `CC_TLS_KEYFILE` and you get 11207, 18093 and 18091 and no plaintext
listeners. Set `CC_ALLOW_PLAINTEXT=true` and you get 11210, 8093 and 8091. Setting both gives you
all six, which is a migration aid (an old client on plaintext, a new one on TLS), not a
destination.

Two things the gateway will not do, both deliberate:

* it will not start in production with neither ("No KV transport is enabled…"), because a
  gateway that cannot accept a connection is a failed gateway, not a quiet one;
* it will not accept PLAIN SASL (the plaintext password mechanism) on an unencrypted
  connection, because that is a password sent in the clear (`CC_AUTH_ALLOW_INSECURE_PLAIN` exists
  for development and is refused by the production configuration check).

Certificate contents: PEM certificate first, then intermediates, plus the private key. The
listener will use it for all three services; Client (mutual) TLS is not implemented, so do not
configure a client-certificate requirement on a load balancer in front of the KV port.

### 2.4 The advertised host, and what clients are told

`CC_ADVERTISED_HOST` is what the gateway puts in the cluster configuration and in `nodesExt` —
the address clients are told to dial. It is never used for binding (`CC_BIND_ADDRESS` is, and it
defaults to `0.0.0.0`).

Rules of thumb:

* one gateway, clients on the same network: the host's own name;
* one gateway behind a load balancer: **the load balancer's name**, because clients bootstrap
  once and then dial what they were told;
* several gateways, clients that bootstrap from any of them: every gateway must advertise the
  same reachable name, and every gateway must use the same service ports, or the answers differ
  depending on which one you ask.

That last point is a real limitation of this release: each gateway describes itself as the single
node in the cluster configuration, and the ports it advertises are the ports it was configured
with (§9.3). Behind a load balancer, publish and advertise one name and one port set; do not give
gateways different port numbers on the same DNS name.

`CC_NODE_NAME` is the node's logical name in that same document (`couchcorner-1` by default). It
is unrelated to the Erlang node name, which is `RELEASE_NODE` and matters only if you run two
releases on one host (§4.6).

### 2.5 Credentials, seeding and rotation

| Situation | What to do |
| --- | --- |
| First boot of a container or an automated install | `CC_AUTO_SEED=true` with `CC_SEED_USERNAME`, `CC_SEED_PASSWORD` (and optionally `CC_SEED_ROLES`, default `cluster_admin`) |
| A VM where a human is watching | `mix cc.seed` once, which prints a generated password exactly once |
| Restarting an existing deployment | Leave seeding on; it is idempotent and never rotates an existing password |
| Deliberately changing the password | `CC_SEED_ROTATE=true` for one start, then remove it |

Seeding requires `CC_SEED_PASSWORD`; without it the gateway refuses to start. It refuses rather
than generating a password and logging it, because a generated password in the container log is
a credential in the container log, and starting with no administrator at all leaves a gateway
that accepts nothing.

Seeding is safe with several gateways starting at once: the loser of the create race treats
"already exists" as success rather than failing its boot, and the listeners are bound *after*
seeding completes, so a health probe cannot turn green before the configured credential exists.
That ordering is why a first boot is not briefly full of 401s.

---

## 3. Recipe A — Amazon RDS for PostgreSQL

The advantage of RDS here is that it is someone else's failover. The disadvantage is that two of
your levers — parameter groups and connection limits — are set through a different API. This
recipe assumes a VPC, a gateway on EC2 or ECS in the same VPC, and no public access.

### 3.1 Create the instance

```bash
# Which 17.x minors exist right now:
aws rds describe-db-engine-versions --engine postgres \
  --query "DBEngineVersions[?starts_with(EngineVersion,'17')].[EngineVersion]" --output text

aws rds create-db-instance \
  --db-instance-identifier couchcorner \
  --engine postgres \
  --engine-version 17.5 \
  --db-instance-class db.r7g.large \
  --allocated-storage 100 \
  --max-allocated-storage 1000 \
  --storage-type gp3 \
  --master-username couchcorner \
  --master-user-password "$(openssl rand -base64 24)" \
  --db-name couchcorner \
  --backup-retention-period 14 \
  --copy-tags-to-snapshots \
  --no-publicly-accessible \
  --vpc-security-group-ids sg-0123456789abcdef0
```

`--db-name couchcorner` creates the database; the master user owns it, which is exactly the
privilege level the migrations need. No `rds_superuser` grant, no extension installation, no
`pg_cron`.

### 3.2 Security group

The gateway needs 5432, and nothing else needs anything:

```bash
aws ec2 authorize-security-group-ingress \
  --group-id sg-0123456789abcdef0 \
  --ip-permissions '[{"IpProtocol":"tcp","FromPort":5432,"ToPort":5432,
                      "UserIdGroupPairs":[{"GroupId":"sg-0fedcba9876543210"}]}]'
```

If you would rather allow a subnet than a security group, allow the *gateway* subnet, not
`0.0.0.0/0`. RDS refuses plaintext only if you tell it to — see the next section.

### 3.3 Parameter group

```bash
aws rds create-db-parameter-group \
  --db-parameter-group-name couchcorner17 \
  --db-parameter-group-family postgres17 \
  --description "CouchCorner storage"

aws rds modify-db-parameter-group \
  --db-parameter-group-name couchcorner17 \
  --parameters \
    "ParameterName=rds.force_ssl,ParameterValue=1,ApplyMethod=immediate" \
    "ParameterName=password_encryption,ParameterValue=scram-sha-256,ApplyMethod=immediate" \
    "ParameterName=log_min_duration_statement,ParameterValue=1000,ApplyMethod=immediate" \
    "ParameterName=checkpoint_completion_target,ParameterValue=0.9,ApplyMethod=immediate"

aws rds modify-db-instance \
  --db-instance-identifier couchcorner \
  --db-parameter-group-name couchcorner17 \
  --apply-immediately
```

Notes on what RDS already gets right, and what to leave alone:

* `shared_buffers` defaults to 25% of instance memory. Leave it.
* `max_connections` defaults to roughly one per 9.5 MB of instance memory
  (`LEAST(DBInstanceClassMemory/9531392, 5000)`). Check the real number rather than the formula:
  `psql "$DATABASE_URL" -tAc 'show max_connections'`. If it is too small, raise it here rather
  than shrinking pools below what your queries need.
* `synchronous_commit` is `on`, which is what the `single-primary` durability profile assumes.
  Do not turn it off to make writes faster; that is the promise the profile makes to clients.
* `rds.force_ssl=1` makes an unencrypted connection impossible, so a misconfigured gateway fails
  loudly instead of quietly crossing the network in the clear.

### 3.4 What not to tune from `deployment/postgres/99-couchcorner.conf`

The file in this repository is for a self-hosted PostgreSQL (§4.3, §5.3). On RDS most of those
settings are cluster-, instance- or size-managed. Copy the *intent* — 25% shared buffers, a
generous `effective_cache_size`, `synchronous_commit = on`, autovacuum on — and leave the
mechanism to parameter groups. Do not paste `shared_buffers = 2GB` into a 1 GB instance.

### 3.5 Connect with TLS, from the gateway

RDS presents a certificate signed by the Amazon RDS CA. Download the bundle once per image or
host:

```bash
sudo curl -fsSL -o /etc/ssl/certs/rds-global-bundle.pem \
  https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
```

Then use a URL that verifies it:

```bash
DATABASE_URL='postgres://couchcorner:THE_PASSWORD@couchcorner.abc123.ap-southeast-2.rds.amazonaws.com:5432/couchcorner?sslmode=verify-full&sslrootcert=/etc/ssl/certs/rds-global-bundle.pem'
```

What the modes mean in CouchCorner (verified against a live server, §8.4):

| `sslmode` | Behaviour |
| --- | --- |
| *(absent)* or `disable` | No TLS. The default, so a server with `ssl = off` still works. |
| `require` | TLS, certificate not verified — libpq semantics. `pg_stat_ssl.ssl` shows `true`. |
| `prefer` | Treated as `require`. libpq would fall back to plaintext; we refuse to silently unencrypt a connection that asked for TLS. |
| `verify-ca` | Verifies the chain against `sslrootcert`, does not check the hostname. Refused if `sslrootcert` is missing. |
| `verify-full` | Verifies the chain and the hostname the connection was opened to. Refused if `sslrootcert` is missing. |

Two practical warnings:

* `verify-full` checks the name you dialled. Dials by IP address fail against a certificate that
  names a hostname, which is the correct outcome and a common surprise.
* the RDS hostname in the URL must be the one in the certificate. Use the instance endpoint
  (`couchcorner.abc123.<region>.rds.amazonaws.com`), not the IP.

### 3.6 Two RDS behaviours worth knowing before you need them

**Failover.** A Multi-AZ *instance* keeps an asynchronously replicated standby; failover promotes
it and can lose the last few committed transactions. A Multi-AZ *DB cluster* replicates
synchronously. Confirm which one you bought and record it next to your durability profile —
CouchCorner's `single-primary` profile promises what the primary acknowledged, not what a
standby received.

During either kind of failover, existing connections break. The gateway's pools use exponential
backoff (capped at 5 s) and reconnect; the health probe reports 503 until they do; requests in
flight fail with a transient error. Do not configure a restart-on-unhealthy policy that
crash-loops the gateway through a 60–120 s failover — it changes nothing about the database and
loses the warm connections as soon as they come back.

**RDS Proxy.** Do not put it in front of this database in transaction-pooling mode. Postgrex
prepares statements per connection, and transaction pooling reassigns the underlying session
between statements, so prepared statements and advisory locks stop working. Session pooling
works but adds a hop for no benefit at these connection counts.

### 3.7 Backups, restores and the CAS epoch

Back up PostgreSQL. There is nothing on the gateway side to back up, and no gateway-side
inventory to keep in sync with the database — a restored database is a complete CouchCorner
cluster.

After restoring to an earlier point in time, **advance the CAS epoch before serving clients**.
CAS tokens are `epoch << 48 | value`; a restore rewinds the allocator, and without a new epoch
the gateway would reissue tokens that clients already hold for newer documents, letting a stale
write win. With every gateway stopped:

```bash
DATABASE_URL=postgres://... /opt/couchcorner/bin/couchcorner eval '
{:ok, _} = Application.ensure_all_started(:cc_storage)
{:ok, _} = Supervisor.start_link(
  CouchCorner.Storage.Pools.child_specs(url: System.get_env("DATABASE_URL"),
    sizes: %{kv: 1, query: 1, admin: 2, migration: 1}), strategy: :one_for_one)
IO.inspect(CouchCorner.Storage.CASAllocator.advance_epoch())
'
# => {:ok, 2}
```

It refuses while any gateway is attached (it counts recent heartbeats in `cc_system.gateways`),
which is why the gateways are stopped first. Restart them afterwards so they reserve from the new
epoch. There is no `couchcorner doctor` command in this release — the call above is the operator
interface, and `docs/operations.md` says the same.

---

## 4. Recipe B — PostgreSQL 17 on Red Hat Enterprise Linux 9

Tested shape: PostgreSQL and the gateway on separate hosts, or on one host for small
deployments. Rocky Linux and AlmaLinux work identically; substitute nothing except the repo
RPM if you use their own PGDG mirrors.

### 4.1 Install PostgreSQL 17

RHEL 9 ships PostgreSQL 13, which is too old. Use the PGDG repository:

```bash
sudo dnf install -y \
  https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-x86_64/pgdg-redhat-repo-latest.noarch.rpm
sudo dnf -qy module disable postgresql
sudo dnf install -y postgresql17-server postgresql17
/usr/pgsql-17/bin/postgresql-17-setup initdb
sudo systemctl enable --now postgresql-17
sudo -u postgres psql -c 'select version()'
```

The data directory is `/var/lib/pgsql/17/data`; the service is `postgresql-17`; the binaries are
under `/usr/pgsql-17/bin` and are *not* on `PATH` by default (a deliberate PGDG choice so that
two majors can coexist).

### 4.2 Role and database

```bash
sudo -u postgres psql <<'SQL'
CREATE ROLE couchcorner LOGIN PASSWORD 'paste-a-generated-password';
CREATE DATABASE couchcorner OWNER couchcorner;
SQL
```

Generate the password rather than choosing one: `openssl rand -base64 24`. The role needs no
`SUPERUSER`, no `CREATEDB`, no `CREATEROLE`. Own it, and it can create the five schemas the
migrations need.

### 4.3 Configuration

```bash
sudo mkdir -p /var/lib/pgsql/17/data/conf.d
sudo cp deployment/postgres/99-couchcorner.conf /var/lib/pgsql/17/data/conf.d/
echo "include_dir = 'conf.d'" | sudo tee -a /var/lib/pgsql/17/data/postgresql.conf
```

Open the file and change three things for your hardware before you start: `max_connections`
(§2.2), `shared_buffers` and `effective_cache_size`.

Then authentication. With `scram-sha-256` on the wire and only the gateway subnet allowed in:

```bash
sudo -u postgres psql <<'SQL'
ALTER SYSTEM SET password_encryption = 'scram-sha-256';
SELECT pg_reload_conf();
SQL
```

In `/var/lib/pgsql/17/data/pg_hba.conf`, replace the default `ident`/`peer` remote lines with:

```
# TYPE  DATABASE     USER         ADDRESS           METHOD
host    couchcorner  couchcorner  10.20.0.0/24      scram-sha-256
local   all          postgres                       peer
```

Reload, then check `SHOW password_encryption` and `SHOW ssl`:

```bash
sudo systemctl reload postgresql-17
sudo -u postgres psql -tAc 'show password_encryption; show ssl;'
```

`ssl = on` with the default self-signed certificate is enough for `sslmode=require`; for
`verify-ca`/`verify-full` you need a certificate signed by a CA your gateway trusts (§8.4).

### 4.4 Firewall and SELinux

```bash
# Only the gateway subnet reaches the database.
sudo firewall-cmd --permanent --zone=internal --add-source=10.20.0.0/24
sudo firewall-cmd --permanent --zone=internal --add-service=postgresql
sudo firewall-cmd --reload
```

SELinux on RHEL 9 is enforcing by default and this deployment needs no boolean changed: an
unconfined service may open outbound TCP, and PostgreSQL's data lives where its policy expects
it. You only need policy work if you move the data directory — then:

```bash
sudo semanage fcontext -a -t postgresql_db_t "/data/pg(/.*)?"
sudo restorecon -Rv /data/pg
```

If you put the gateway behind a reverse proxy on the same host, that is an HTTP proxy policy
question, not a CouchCorner one.

### 4.5 Install the gateway

Build the release on a machine with the same OS family and architecture (the release contains a
BEAM VM and NIFs; a glibc difference is a startup failure, not a warning). Building it in the
project's Docker image and copying the tarball out is the reliable way:

```bash
MIX_ENV=prod mix release --overwrite
tar -C _build/prod/rel -czf couchcorner-0.13.0.tar.gz couchcorner
scp couchcorner-0.13.0.tar.gz gateway-1:/tmp/
```

On the gateway host:

```bash
sudo useradd --system --home-dir /opt/couchcorner --shell /usr/sbin/nologin couchcorner
sudo mkdir -p /opt/couchcorner /etc/couchcorner
sudo tar -C /opt/couchcorner --strip-components=1 -xzf /tmp/couchcorner-0.13.0.tar.gz
sudo install -m 0644 deployment/systemd/couchcorner.service /etc/systemd/system/couchcorner.service
sudo install -m 0640 -o root -g couchcorner \
  deployment/systemd/couchcorner.env.example /etc/couchcorner/couchcorner.env
```

Edit `/etc/couchcorner/couchcorner.env`. The minimum is three lines:

```bash
DATABASE_URL=postgres://couchcorner:THE_PASSWORD@db-1.internal:5432/couchcorner?sslmode=require
CC_TLS_CERTFILE=/etc/couchcorner/tls/server.pem
CC_TLS_KEYFILE=/etc/couchcorner/tls/server.key
```

Then:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now couchcorner
sudo journalctl -u couchcorner -n 30 --no-pager
```

The unit runs `bin/couchcorner start`, which execs into the BEAM and stays in the foreground
(`Type=simple`); `ExecStop` uses `bin/couchcorner stop`, which asks the node to shut down through
its own distribution channel so the supervision tree stops in order. `LimitNOFILE=65536` matters:
one file descriptor per client connection, plus ports, timers and the log.

If you do not want a distributed Erlang listener at all — one gateway per host, no `rpc` — add
`RELEASE_DISTRIBUTION=none` to the environment file and delete `ExecStop`; systemd's `SIGTERM`
stops the BEAM cleanly (verified: the release logs `SIGTERM received - shutting down`).

### 4.6 Two gateways on one host (or three on one VM)

Each gateway needs its own ports and its own Erlang node name:

```bash
# /etc/couchcorner/couchcorner-b.env
CC_KV_PORT=11217
CC_KV_PLAINTEXT_PORT=11220
CC_QUERY_PORT=18103
CC_QUERY_PLAINTEXT_PORT=8103
CC_MANAGEMENT_PORT=18101
CC_MANAGEMENT_PLAINTEXT_PORT=8101
RELEASE_DISTRIBUTION=name
RELEASE_NODE=couchcorner-b@127.0.0.1
```

The release defaults to a *short* Erlang node name (`sname`), which rejects a name containing a
dot; `RELEASE_DISTRIBUTION=name` plus an `@host` spelling is what makes a second node possible.
Without it the second gateway fails with `Protocol 'inet_tcp': the name couchcorner@host seems to
be in use by another Erlang node`.

In practice, one gateway per host and more hosts is simpler than two per host: the ports,
`CC_ADVERTISED_HOST` and the load balancer all stay uniform (§2.4).

---

## 5. Recipe C — PostgreSQL 17 on Ubuntu 24.04

Ubuntu 24.04 ships PostgreSQL 16. The schema needs 17, so use PGDG.

### 5.1 Install

```bash
sudo install -d /usr/share/postgresql-common/pgdg
sudo curl -fsSL -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc \
  https://www.postgresql.org/media/keys/ACCC4CF8.asc
echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] \
https://apt.postgresql.org/pub/repos/apt noble-pgdg main" |
  sudo tee /etc/apt/sources.list.d/pgdg.list
sudo apt update
sudo apt install -y postgresql-17 postgresql-client-17
sudo systemctl status postgresql@17-main --no-pager
```

Ubuntu's packaging creates a cluster called `main` with its own configuration directory per
cluster: `/etc/postgresql/17/main/`. That is the directory to edit, not `/var/lib/postgresql`.
`conf.d` already exists and is included.

### 5.2 Role and database

```bash
sudo -u postgres psql <<'SQL'
CREATE ROLE couchcorner LOGIN PASSWORD 'paste-a-generated-password';
CREATE DATABASE couchcorner OWNER couchcorner;
SQL
```

### 5.3 Configuration

```bash
sudo cp deployment/postgres/99-couchcorner.conf /etc/postgresql/17/main/conf.d/
sudo systemctl reload postgresql@17-main
```

Then `pg_hba.conf` in the same directory — the packaged default trusts `local` connections for
the `postgres` user and uses `scram-sha-256` for host connections, which is what you want; add
the database-specific line so the rule is explicit:

```
host    couchcorner  couchcorner  10.20.0.0/24    scram-sha-256
```

`listen_addresses` defaults to `localhost`. If the gateway is on another host, set it to the
database host's private address (or `*`, with the firewall doing the filtering) in
`postgresql.conf` and reload.

Firewall, if `ufw` is in use:

```bash
sudo ufw allow from 10.20.0.0/24 to any port 5432 proto tcp
```

### 5.4 Verify from the gateway host before installing anything

```bash
psql "postgres://couchcorner:THE_PASSWORD@db-1.internal:5432/couchcorner?sslmode=require" \
  -c 'select version(), current_user, current_database()'
```

If this fails, the gateway will fail the same way and for the same reason. Fix it here.

### 5.5 Install the gateway

Identical to §4.5 — same tarball layout, same unit, same environment file. The only Ubuntu
specifics are the paths you do *not* need (`/opt/couchcorner` is ours, not the distribution's)
and the fact that `systemd` on Ubuntu 24.04 has `ProtectSystem=full` available, which the unit
uses.

---

## 6. Recipe D — Docker and Compose

### 6.1 The three images

| Image | Dockerfile | What is inside | Use it for |
| --- | --- | --- | --- |
| `couchcorner` | `deployment/docker/Dockerfile` | The gateway. The OTP release on `debian:bookworm-slim`, no Mix, no compiler, no client libraries | The production shape. Your database is somewhere else: RDS, a managed PostgreSQL, another host |
| `couchcorner-postgres` | `deployment/docker/postgres.Dockerfile` | PostgreSQL 17.2 with the storage settings a gateway wants, and `pg_isready` as its health check | Running the database yourself without hand-tuning a stock image |
| `couchcorner-allinone` | `deployment/docker/allinone.Dockerfile` | PostgreSQL and the gateway in one container, started by a small entrypoint | Evaluation, a demo, a laptop, a test that needs a real server from one `podman run` |

The gateway image is a two-stage build: `elixir:1.18.3-otp-27-slim` compiles and builds the
release, `debian:bookworm-slim` runs it. The runtime image has no Mix, no Erlang toolchain, no
source, no compiler, and no database client. It runs as an unprivileged user (`couchcorner`),
defaults to `CC_AUTO_MIGRATE=true`, and its release `tmp` directory is the only path it needs to
write, so a read-only root filesystem works with `--tmpfs /opt/couchcorner/tmp`.

All three carry a `HEALTHCHECK`, and all three report it identically when you ask:

```
$ podman create --name hc ghcr.io/OWNER/couchcorner:0.13.0 && podman inspect hc --format '{{.Config.Healthcheck.Test}}'
[CMD-SHELL curl -fs "http://127.0.0.1:${CC_MANAGEMENT_PLAINTEXT_PORT:-8091}/couchcorner/v1/health" || curl -fsk "https://127.0.0.1:${CC_MANAGEMENT_PORT:-18091}/couchcorner/v1/health" || exit 1]
```

That `HEALTHCHECK` survives only if the image is built with `--format docker`. `podman build`
defaults to the OCI image format, which has nowhere to put the instruction, so it is dropped with
a warning and `podman ps` shows `healthy` never. The CI builds pass `--format docker` for this
reason (§8.10); if you build by hand and care about health status, do the same.

### 6.2 Build them yourself

```bash
podman build --network=host --format docker -f deployment/docker/Dockerfile         -t couchcorner:0.13.0          .
podman build --network=host --format docker -f deployment/docker/postgres.Dockerfile -t couchcorner-postgres:0.13.0 .
podman build --network=host --format docker -f deployment/docker/allinone.Dockerfile -t couchcorner-allinone:0.13.0 .
docker build -f deployment/docker/Dockerfile -t couchcorner:0.13.0 .   # same files, Docker syntax
```

Or, the same three builds with the flags already right:

```bash
make images        # builds all three, tagged with @version from mix.exs
make image-smoke   # starts them and proves they serve a client (§6.10)
```

`--network=host` is what lets `mix deps.get` and `apt-get` reach the network inside the build; the
commands are otherwise ordinary Dockerfile builds. The first build compiles the release, which is
the slow part; later builds reuse layers.

### 6.3 The images CI publishes

`.github/workflows/container-images.yaml` builds all three with podman and pushes them to the
GitHub Container Registry:

```
ghcr.io/OWNER/couchcorner              the gateway
ghcr.io/OWNER/couchcorner-postgres     the database
ghcr.io/OWNER/couchcorner-allinone     both, for evaluation
```

| Trigger | Platforms | Published |
| --- | --- | --- |
| Pull request touching `apps/`, `config/`, `mix.exs`, `mix.lock`, `deployment/` or the workflow | `linux/amd64` | No — built and smoke-tested only |
| Push to `main` | `linux/amd64` | Yes: `0.13.x`, `sha-<12>`, `main`, `latest` |
| Tag `v*` | `linux/amd64`, `linux/arm64` | Yes: `0.13.x`, `sha-<12>`, and the tag name |
| `workflow_dispatch` | your choice | Your choice |

The version comes from `@version` in `mix.exs`, so the image tag and the release agree without a
second place to edit. Nothing is published from a pull request: the push step is gated on the
event, and a fork's token could not push anyway.

Arm64 is a release-tag and on-demand build on purpose. It is compiled under qemu, which turns a
15-minute build into a long one, and paying that on every push would make the common path worse
for no benefit. A manifest list cannot be run, so on multi-platform runs the workflow builds the
host platform a second time (layer cache makes it nearly free) purely to have something to start.

Every image is smoke-tested before it is pushed, and after: the `published-images` job pulls the
`sha-<12>` tags it just wrote and runs the gateway against the published PostgreSQL. A green
workflow therefore means "these images served a client", not "these images built". Credentials:
`GITHUB_TOKEN` and nothing else. No Docker Hub account, no registry secret to rotate.

#### A run asks for the branch, not for a commit id

`actions/checkout` defaults to fetching the exact commit named in the event. A server is not
obliged to serve an arbitrary commit by hash, so a run that starts after the branch has moved on —
or before every mirror behind the push has the objects — dies in checkout with

```
Error: fatal: couldn't find remote ref 3e8d175b8f6a118e71f11bc40cd70af429cbe33ad2a581300dbf7111a810db0d
```

before a single step of this repository runs. That is not a red build of this code; it is the
runner asking for something the remote would not give it.

So every job checks out `github.ref` — the branch or tag that triggered the run, which every
server can answer — and the first step afterwards resolves `HEAD` and compares it with the commit
the run was queued for:

* the commit is present and is `HEAD`: build it;
* the commit is present and is an ancestor of `HEAD`: the branch moved on between the push and the
  run. Build `HEAD` and say so in a warning, because that is the newer code and the concurrency
  group is already cancelling runs it supersedes;
* the commit is not present at all: fetch the ref again, up to five times fifteen seconds apart,
  which is enough for a mirror to catch up with a push. After that the run fails with a message
  saying which of the two it was, instead of a red X beside a commit nobody looks at.

The tags follow from that: `sha-<12>` and `org.opencontainers.image.revision` name the commit that
was actually built, so an image never carries a tag describing a tree it did not come from. The
`image` job refuses to build if `HEAD` differs from the commit `plan` resolved, because a branch
that moves between jobs would otherwise produce four images with one tag and two trees.

#### The workspace has to use the server's object format

`git init` creates a SHA-1 repository. A server that stores its objects under SHA-256 refuses every
fetch from such a client, and says exactly that:

```
fatal: mismatched algorithms: client sha1; server sha256
```

This one is total and it happens inside checkout, so no step of this repository can catch it. Each
job therefore starts by reading one ref from the server and measuring the object id: 40 characters
is SHA-1, 64 is SHA-256. It sets `git config --global init.defaultObjectFormat` accordingly
*before* `actions/checkout` creates the workspace, so the repository git makes is one the server
will talk to.

The probe authenticates with the same header `actions/checkout` uses, is capped at thirty seconds
per attempt (a route that cannot answer should cost half a minute, not the job), and if neither
attempt answers it leaves git's default alone and warns rather than guessing — a wrong guess would
turn a clear error into a confusing one.

The reproduction and the recovery are in §8.10.

### 6.4 Run one gateway

```bash
docker run -d --name couchcorner \
  -e DATABASE_URL='postgres://couchcorner:secret@db.internal:5432/couchcorner?sslmode=require' \
  -e CC_TLS_CERTFILE=/tls/server.pem \
  -e CC_TLS_KEYFILE=/tls/server.key \
  -e CC_ADVERTISED_HOST=couchcorner.example.internal \
  -e RELEASE_DISTRIBUTION=none \
  -e CC_POOL_KV=16 -e CC_POOL_QUERY=8 -e CC_POOL_ADMIN=4 -e CC_POOL_MIGRATION=2 \
  -v /etc/couchcorner/tls:/tls:ro \
  -p 11207:11207 -p 18091:18091 -p 18093:18093 \
  ghcr.io/OWNER/couchcorner:0.13.0
```

Then:

```bash
curl -fsS https://127.0.0.1:18091/couchcorner/v1/health   # TLS listener: use https
docker inspect --format '{{.State.Health.Status}}' couchcorner
```

`RELEASE_DISTRIBUTION=none` is the right default in a container: one node per container, no
distributed Erlang port open, and `docker stop`'s `SIGTERM` shuts the BEAM down in order. Drop it
only if you intend to use `docker exec ... bin/couchcorner rpc`.

### 6.5 Run the database image

```bash
podman network create cc
podman run -d --name cc-db --network cc \
  -e POSTGRES_USER=couchcorner -e POSTGRES_PASSWORD=secret -e POSTGRES_DB=couchcorner \
  -v cc-db-data:/var/lib/postgresql/data \
  ghcr.io/OWNER/couchcorner-postgres:0.13.0

podman run -d --name cc-gw --network cc \
  -e DATABASE_URL='postgres://couchcorner:secret@cc-db:5432/couchcorner' \
  -e CC_ALLOW_PLAINTEXT=true -e CC_AUTO_SEED=true -e CC_SEED_PASSWORD=secret \
  -e CC_ADVERTISED_HOST=127.0.0.1 \
  -p 11210:11210 -p 8091:8091 -p 8093:8093 \
  ghcr.io/OWNER/couchcorner:0.13.0
```

The database image bakes in `deployment/postgres/00-couchcorner-container.conf`, which is sized
for a container rather than a host: `max_connections=200`, `shared_buffers=256MB`,
`effective_cache_size=1536MB`, `work_mem=8MB`, `synchronous_commit=on`, `random_page_cost=1.1`.
It is a starting point, not a tuned system — give the container more memory and raise
`shared_buffers` with `-c shared_buffers=2GB`, which the image's `include_dir` accepts as an
ordinary command-line override. The host-sized `deployment/postgres/99-couchcorner.conf` is also
in the image at `/opt/couchcorner/postgres/99-couchcorner.conf.sample`, for when you move out of a
container (§4.3, §5.3).

Do not put this image behind `RDS Proxy`-style transaction pooling: the gateway uses prepared
statements and advisory locks (§2.2, §3.6).

### 6.6 Run everything in one container, for evaluation

```bash
podman volume create cc-eval-data
podman run -d --name cc-eval \
  -v cc-eval-data:/var/lib/postgresql/data \
  -e POSTGRES_PASSWORD=eval-secret \
  -e CC_SEED_PASSWORD=eval-secret \
  -p 11210:11210 -p 8091:8091 -p 8093:8093 \
  ghcr.io/OWNER/couchcorner-allinone:0.13.0

podman logs -f cc-eval | grep 'CouchCorner started'
curl -fsS http://127.0.0.1:8091/couchcorner/v1/health
# {"status":"ok","version":"7.6.0"}
```

The entrypoint starts PostgreSQL, waits for `pg_isready`, derives
`DATABASE_URL=postgres://…@127.0.0.1:5432/…` from the `POSTGRES_*` variables, starts the gateway
as the `postgres` user, and then waits on either process. `SIGTERM` stops the gateway first and
then PostgreSQL with a fast shutdown, and `podman stop` exits `0` rather than reporting a kill.

The volume is not optional if you care about the data: without it, removing the container removes
the database. With it, `podman stop`/`podman start` (or a new image) keeps everything.

What this image is not: production. Two server processes share one container and one
`localhost`-only PostgreSQL, with plaintext transport and a seeded password from the environment.
Use it to try the API, run an application test suite against a real server, or demonstrate the
thing. Move to §6.4 plus a real database before anyone depends on it.

### 6.7 Compose: the fast path to a working deployment

```bash
docker compose -f deployment/compose/compose.yaml up -d --build
docker compose -f deployment/compose/compose.yaml ps
curl -fsS http://127.0.0.1:8091/couchcorner/v1/health
curl -fsS -u application:password http://127.0.0.1:8091/pools/default | head -c 200
```

That brings up PostgreSQL 17 (`max_connections=200`, `synchronous_commit=on`), waits for it to
be healthy, then starts the gateway with migrations and seeding enabled, so the first request
you make already authenticates. The password is a development default in the compose file; set
`CC_SEED_PASSWORD` in your shell (or a `.env` file next to the compose file) before you expose
anything.

Two opt-in profiles ship with it:

| Profile | What it starts | Why |
| --- | --- | --- |
| `reference` | A pinned `couchbase:community-7.6.6` on ports 11211/18094/18095 | Differential conformance runs against the real thing (§8.3) |
| `chaos` | Toxiproxy on 8474 and a proxy range | Fault injection: latency, resets, partitions |

```bash
docker compose -f deployment/compose/compose.yaml --profile reference up -d
```

### 6.8 TLS in containers

Mount the certificate and key; do not bake them in. If a TLS-terminating proxy sits in front,
the gateway can stay on plaintext inside the container network — but then it must be
`CC_ALLOW_PLAINTEXT=true` and the proxy is now part of your security boundary. Both are valid
choices; make one deliberately.

### 6.9 Upgrades and persistence

```bash
# new image
docker compose -f deployment/compose/compose.yaml build couchcorner
docker compose -f deployment/compose/compose.yaml up -d couchcorner
```

The new container applies migrations at boot under an advisory lock and then binds its listeners,
so a compose stop/start of several replicas at once is safe (§8.6). Nothing on the gateway's
filesystem survives in a way that matters — do not mount a volume for it; mount one for
PostgreSQL, which is where the data is.

Back up with `pg_dump` on the compose database, exactly as you would for any PostgreSQL:

```bash
docker compose -f deployment/compose/compose.yaml exec postgres \
  pg_dump -U couchcorner --schema='cc_*' -Fc couchcorner > couchcorner-$(date +%F).dump
```

### 6.10 Smoke-test an image yourself

`deployment/docker/smoke-test.sh` is the same script CI runs. It takes an image, starts it, and
asserts four things in order: the gateway's own health probe answers, a document written over the
binary protocol reads back byte for byte, SQL++ sees that document, and the management API
answers an authenticated request.

```bash
deployment/docker/smoke-test.sh allinone localhost/couchcorner-allinone:0.13.0
deployment/docker/smoke-test.sh gateway  localhost/couchcorner:0.13.0 localhost/couchcorner-postgres:0.13.0
```

```
[smoke] running localhost/couchcorner-allinone:0.13.0
[smoke] health ok
[smoke] KV set/get ok
[smoke] SQL++ ok
[smoke] management ok
[smoke] PASS: allinone image localhost/couchcorner-allinone:0.13.0
```

It works with `podman` or `docker` (whichever is on `PATH`; override with `CC_CONTAINER_ENGINE`),
uses host ports 21210/28093/28091 (override with `CC_SMOKE_KV_PORT`, `CC_SMOKE_QUERY_PORT`,
`CC_SMOKE_MGMT_PORT`), and removes its containers and network on exit. What it does not assert:
performance, TLS, or anything the conformance suite covers (§8.9).

---

## 7. Moving an application off Couchbase Community Edition

The short version: CouchCorner speaks the same binary protocol, the same SQL++ HTTP API and the
same bootstrap documents, so the application changes are a connection string, a handful of
SQL++ dialect details, and whatever operational tooling you had pointed at Couchbase's
statistics endpoints. The data move is a `cbexport` and an import, with a write freeze for the
duration.

### 7.1 What maps, and what does not

| Couchbase Community Edition | CouchCorner | Note |
| --- | --- | --- |
| KV: get/upsert/insert/replace/remove/touch/append/prepend/counter | Yes | Including CAS semantics; `KEY_EEXISTS` for a lost CAS race and for ADD-at-existing-key |
| Subdocument (single and multi-path lookup/mutate) | Yes | |
| Collections and scopes | Yes | Bucket → scope → collection, same paths |
| TTL and expiry | Yes | Absolute expiry in storage, plus a sweeper for physical cleanup |
| SQL++ (`POST /query/service`, `cbq`) | Yes, large subset | See §7.9 for the dialects that differ |
| Secondary indexes (`CREATE INDEX`, `EXPLAIN`) | Yes | Explicit `CREATE INDEX`; no automatic index advisor |
| Management bootstrap (`/pools`, bucket config, manifests) | Yes | Statistics, rebalance, XDCR, search, RBAC administration: no |
| Durability `majority` | Yes | Under the default `single-primary` profile |
| Durability `persist_to(2)` / `replicate_to(2)` | Refused with `durability_impossible` | A single PostgreSQL primary has no replicas to wait for |
| Mutation tokens / `at_plus` for clients | Not delivered to clients yet | The `seqno` HELLO feature is deliberately withheld (§11) |
| DCP, XDCR, Eventing, FTS, Analytics | No | Not implemented, not planned in this release |
| Rebalance, failover, per-node statistics | No | Not a cluster; PostgreSQL HA is how you get these |
| SDK transactions | No | Excluded from the certified profile |

### 7.2 Inventory first

Do not migrate a bucket you have not counted.

```bash
# Per collection document counts, using the source cluster's own query service.
cbq -u Administrator -p password -e couchbase://cb.internal \
  --script 'SELECT COUNT(*) FROM default._default._default;'
```

Record, for each collection: document count, whether any documents are binary (non-JSON),
whether any use TTLs, and whether any keys rely on a key pattern your application constructs
rather than stores.

Binary documents are the one thing `cbexport json` cannot carry. Find them before you promise a
cutover date: `cbexport` will fail on a non-JSON document rather than silently mangle it.

### 7.3 Export from Couchbase

```bash
cbexport json \
  -c couchbase://cb.internal -u Administrator -p password \
  -b default \
  --include-data default.app.profiles \
  -f lines --include-key key \
  -o /srv/export/profiles.jsonl
```

`--include-data` takes the keyspace path (`bucket.scope.collection`). `-f lines
--include-key key` produces one JSON object per line, `{"key": ..., "value": {...}}`, which is
what the importer reads by default.

### 7.4 Import into CouchCorner

Create the bucket, scope and collection first — the importer writes through the KV protocol and
will not invent a keyspace:

```bash
CC=http://127.0.0.1:8091
curl -fsS -u application:password -X POST "$CC/pools/default/buckets" -d name=app -d ramQuotaMB=128
curl -fsS -u application:password -X POST "$CC/pools/default/buckets/app/scopes" -d name=profiles
curl -fsS -u application:password -X POST \
  "$CC/pools/default/buckets/app/scopes/profiles/collections" -d name=docs
```

Then import — trial first, with verification:

```bash
python3 scripts/import_docs.py \
  --source /srv/export/profiles.jsonl \
  --host cc-1.internal --kv-port 11210 --query-port 8093 \
  --user application --password '...' \
  --bucket app --scope profiles --collection docs \
  --threads 8 --limit 100 --verify
```

Measured on this workstation against a release build: 250 documents in 0.3 s (746 docs/s) on four
threads, and `verify: imported=250 query_count=250`. The trial is cheap; run it, then run the
full file without `--limit`.

What the importer preserves and what it does not:

* the JSON body, byte for byte, as a JSON document (datatype 1, flags 0);
* `flags` and `expiry` if the export line carries them (expiry is absolute Unix seconds and is
  converted to the KV relative form at write time);
* **not** CAS, vBuckets, or extended attributes — none of them are in a `cbexport` file, and
  inventing them would be worse than losing them. CAS is assigned by CouchCorner, because a CAS
  from another cluster means nothing on this one.

Re-running an import is not a no-op: it is an ingestion tool, not a resumable migration format.
Import into a collection you can drop and repeat.

### 7.5 The offline, resumable format (CouchCorner to CouchCorner)

For a migration between two CouchCorner clusters — or a re-import you can verify two ways — use
the offline format rather than the JSON Lines bridge (`apps/cc_migration`, ADR 0017):

```elixir
# export
{:ok, count} = CouchCorner.Migration.export(namespace, "/srv/export/profiles")
# verify the files hashed the way the manifest says
{:ok, _} = CouchCorner.Migration.verify("/srv/export/profiles")
# import into a second collection; resumable, verified chunk by chunk
{:ok, report} = CouchCorner.Migration.import("/srv/export/profiles", target_namespace)
# verify the database holds what the files describe
{:ok, check} = CouchCorner.Migration.verify_imported("/srv/export/profiles", target_namespace)
```

`scripts/migration_rehearsal.exs` runs that whole path over live data and asserts the result. It
is the one path that preserves binary documents, absolute expiry, datatype and flags exactly, and
it is the one that tells you after an interrupted import where it stopped.

### 7.6 Cutover runbook

1. **Freeze writes** to the source collections (or put the application in read-only mode). There
   is no DCP consumer in this release, so `cbexport` sees a snapshot: anything written during
   the export is either missed or duplicated. This is the one place where a real Couchbase
   deployment is easier; plan the window rather than pretending it does not exist.
2. **Export** each collection (§7.3).
3. **Create** the target bucket, scopes and collections (§7.4).
4. **Import**, trial first, then full, with `--verify`.
5. **Compare counts** with the inventory from step 7.2, per collection.
6. **Spot-check** documents your application actually reads — not random keys, the hot ones.
7. **Change the connection string**: `couchbase://cb.internal` → the gateway's advertised host.
   Query endpoints move from `http://cb.internal:8093` to the gateway's 8093/18093.
8. **Run the application's own smoke tests** against CouchCorner, not the conformance suite.
9. **Keep the source untouched and read-only** for a rollback window you can name. Rollback is
   a connection-string change in the other direction, which is why step 1 matters.
10. **Decommission** the source when the window closes.

Numbers to size the window with: the L12 rehearsal exported 20,000 documents in 220 ms (40
chunks), verified the files in 47 ms, imported in 860 ms and verified the imported data in
425 ms. The JSON Lines bridge through the KV protocol is slower — hundreds of documents per
second per thread — because every document is a protocol round trip rather than a `COPY`-shaped
batch. For a few million documents, expect minutes per thread, not seconds.

### 7.7 What an operator gains, and gives up

| You give up | You get |
| --- | --- |
| Rebalance, per-node statistics, cluster manager UI | PostgreSQL's backup, PITR, read replicas, and the monitoring you already run |
| XDCR, Eventing, FTS, Analytics | SQL for everything, joins included, without a second system |
| Multi-node sharding of a bucket | One database, sized like a database |
| Couchbase's own failover drills | The failover drills your PostgreSQL team already has |

That trade is the point of the project. If your application depends on XDCR or Eventing, this
release does not replace Couchbase and §11 will tell you so.

### 7.8 SDK compatibility — what to test, not what to assume

The KV protocol and the bootstrap documents are implemented and exercised by the conformance
suite and by §8. On the machine used to prepare this release, the Python SDK 4.7.0 aborts inside
its own C++ JSON parser before it opens a socket
(`tao::json::events::from_string:1:1: no valid JSON`), so **an end-to-end SDK bootstrap is not
claimed**. Treat "does my SDK version work against CouchCorner" as something you verify, with the
conformance suite as the first stop:

```bash
make test-conformance KV_TARGET=cc-1.internal:11210 \
  CC_CONFORMANCE_USER=application CC_CONFORMANCE_PASSWORD='...'
```

That runs the same cases against CouchCorner and, with `CC_REFERENCE=cb.internal:11210`, against
a real 7.6 server for comparison.

### 7.9 SQL++ details that differ

Known and intentional differences, so that they are not surprises during cutover:

* **No `MERGE`** statement in this release (roadmap).
* **No `N1QL` hints, no `USE KEYS` on `JOIN`, no `LET`/`LETTING` window functions** where the
  compiler rejects them: the parser is a subset and says `not_supported` rather than guessing.
* **`CREATE INDEX` is explicit**; there is no index advisor and no automatic index for a
  collection.
* **`EXPLAIN` shows PostgreSQL's plan**, because that is what executes. It is more useful for
  tuning than Couchbase's plan but not identical to it.
* **No `system:` catalogs**; index metadata is available through the management API's
  `indexStatus`, not through `system:indexes`.
* **Query memory quota** is not configurable per request in this release (roadmap L13); the
  PostgreSQL settings in §4.3 are the knob.
* **Reserved words as field names need backticks**, exactly as in N1QL: ``d.`where` `` parses,
  `d.where` is a syntax error at the keyword.

---

## 8. Proving the deployment works

Every command below was run against a release build in this repository; where output is quoted,
it is copied from that run.

### 8.1 Health, without credentials

```bash
curl -fsS http://127.0.0.1:8091/couchcorner/v1/health
# {"status":"ok","version":"7.6.0"}
```

`200` means: the storage pool is up and at least one listener is bound. `503
{"status":"degraded"}` means the process is alive but storage is not reachable. It returns only
`status` and `version` — no data, no counts, no configuration — which is what makes it safe to
expose unauthenticated to a container probe or a load balancer.

### 8.2 From inside the node

```bash
/opt/couchcorner/bin/couchcorner rpc 'IO.inspect(CouchCorner.Health.info())'
```

```
%{
  version: "7.6.0",
  listeners: %{cc_management_plaintext: 8091, cc_kv_plaintext: 11210, cc_query_plaintext: 8093},
  ready: true,
  pools: %{query: true, kv: true, admin: true, migration: true}
}
```

Needs `RELEASE_DISTRIBUTION` to be a node name (§6.4), so on a container without distribution
use the HTTP probe instead.

### 8.3 Management bootstrap and an authenticated request

```bash
curl -fsS -u application:password http://127.0.0.1:8091/pools/default | head -c 400
curl -fsS -u application:password http://127.0.0.1:8091/pools/default/buckets/default
```

Authentication is required on *every* management path, including `/pools`. A wrong password is
`401`; a valid user without the role is `403` (not `404` — the endpoint exists, you may not see
it). Absent endpoints (`/settings/stats`, `/pools/default/rebalanceProgress`,
`/settings/rbac/users`) return `404` rather than fabricated data.

### 8.4 TLS: prove the mode you chose

`scripts/check_sslmode.sh` connects with each `sslmode` against a server whose certificate is
self-signed (the hardest case: a leaf with no CA bit). Measured:

```
server certificate: CN=jamuna (self-signed, no CA bit)
require            CONNECTED ssl=[true]
prefer             CONNECTED ssl=[true]
disable            CONNECTED ssl=[false]
verify-ca          REFUSED   temp_failure
verify-full(ip)    REFUSED   temp_failure
verify-full(no CA) REFUSED   config (needs sslrootcert)
verify-ca(missing) REFUSED   temp_failure
```

Read that as: encryption is on when asked for, verification is genuinely on in the verifying
modes (it refuses a certificate it cannot chain), and a verifying mode without a CA file is
refused at configuration time. The success case needs a CA-signed certificate — RDS's bundle or
your own CA — which this workstation does not have.

### 8.5 A KV and query round trip, from the wire

```bash
python3 - <<'PY'
import sys; sys.path.insert(0, "conformance")
import memcached, query
kv = memcached.connect("127.0.0.1", 11210, "application", "password", "default")
print(kv.set(b"smoke-001", b'{"site":"indiranagar","bikes":4}', flags=0, expiry=0).status)
print(kv.get(b"smoke-001").value)
q = query.Client("127.0.0.1", 8093, "application", "password")
print(q.execute("SELECT RAW COUNT(*) FROM `default`._default._default"))
PY
```

`scripts/synthetic_workload.py` is the full version. Its default run loads 2,000 profiles over 8
concurrent connections (1,824 ops/s measured on this workstation), then a mixed phase of gets, CAS
replaces, counters and subdocuments, a 2-second-TTL session phase, a SQL++ phase with
`COUNT`/`AVG`/`GROUP BY`/`UNNEST`/`EXPLAIN` and an index created while writes continue, and
finally assertions on what must be true: no lost CAS updates, nulls preserved, missing fields
omitted, an injection string matching nothing, the index returning the same rows as the scan.
`--profiles 20000 --threads 16` reaches ~2,600 ops/s with p99 under 8 ms for KV and ~61 ms for
query, 110 MB resident. It reports per-operation p50/p95/p99 and fails on any unexpected error
status.

Measured on the default run:

```
loaded 2000 documents in 1.10s (1824 ops/s)
mixed phase finished in 0.68s, 4409 operations
get                n=1302  p50=   1.60ms p95=   2.68ms p99=   3.25ms
set                n=2000  p50=   4.43ms p95=   5.57ms p99=   6.25ms
query              n=10    p50=  38.36ms p95=  40.33ms p99=  40.33ms
all invariants held
```

**What is not implemented: metrics.** `scripts/synthetic_workload.py` reports the latencies it
measured; the server does not export them.

### 8.6 Two gateways, one database

`scripts/deployment_rehearsal.sh` is the deployment claim made executable: both gateways start at
once with migration and seeding enabled, a document written through the first is read through the
second, SQL++ agrees on both, stopping one leaves the other serving, restarting it comes back
healthy, and afterwards exactly one document and exactly one administrator exist with no errors in
either log.

```
== two gateways start concurrently, both asking for migrations and seeding
both healthy
== write through cc-a, read through cc-b, query on both
KV   written on cc-a:11210, read on cc-b:11211
SQL++ same document counted and projected on both gateways
== stop cc-a: cc-b keeps serving
KV   still readable through the surviving gateway
== restart cc-a on the same ports
cc-a healthy again
== the schema was applied once and the administrator created once
documents=1 users=1
errors in gateway logs: 0
deployment rehearsal: OK (two gateways, one database, no shared node)
```

Run it against your own build before you trust this document:

```bash
make deployment-rehearsal
```

### 8.7 The gateway image, built by hand

Built and started against the PostgreSQL from §5, with no Docker daemon involved:

```
$ podman build --network=host -f deployment/docker/Dockerfile -t couchcorner:0.13.0 .
Successfully tagged localhost/couchcorner:0.13.0

$ podman run -d --network=host -e DATABASE_URL=... -e CC_AUTO_MIGRATE=true -e CC_AUTO_SEED=true \
    -e CC_ALLOW_PLAINTEXT=true couchcorner:0.13.0
$ curl -fsS http://127.0.0.1:8091/couchcorner/v1/health
{"status":"ok","version":"7.6.0"}
$ podman logs cc-container | tail -3
[info] keyspace ready: default._default._default
[info] created administrative user application
[info] CouchCorner started: database=... listeners=[cc_kv_plaintext=11510, cc_query_plaintext=8393, cc_management_plaintext=8391]
```

and from a client, against the container's ports:

```
set: 0
get: b'{"where":"container","n":1}'
query: (200, [1])
pools: 200
```

The `HEALTHCHECK` is honoured by Docker. `podman build` drops it unless you pass `--format docker`,
because the default OCI image format has nowhere to put that instruction; the packaged builds in
§8.10 pass it and are checked for it.

### 8.8 A pristine PostgreSQL, built the way the recipes describe

The RHEL and Ubuntu recipes were exercised against a server created from nothing on this
workstation: `initdb`, the tuning drop-in from `deployment/postgres/99-couchcorner.conf`, one
plain `LOGIN` role owning one database, and then the release pointed at it with
`CC_AUTO_MIGRATE=true CC_AUTO_SEED=true`:

```
$ initdb -D /tmp/pgdeploytest -U postgres --auth-host=scram-sha-256
$ cp deployment/postgres/99-couchcorner.conf /tmp/pgdeploytest/conf.d/
$ psql -h /tmp -p 55432 -U postgres \
    -c "CREATE ROLE couchcorner LOGIN PASSWORD '...'" \
    -c "CREATE DATABASE couchcorner OWNER couchcorner"
$ /opt/couchcorner/bin/couchcorner start        # CC_AUTO_MIGRATE=true CC_AUTO_SEED=true
[info] applied migrations: 0001_system.sql ... 0006_query_functions.sql
[info] created administrative user application
[info] CouchCorner started: listeners=[cc_kv_plaintext=11610, cc_query_plaintext=8493, cc_management_plaintext=8491]

$ curl -fsS http://127.0.0.1:8491/couchcorner/v1/health
{"status":"ok","version":"7.6.0"}

get:   b'{"site":"whitefield","bikes":2}'          # KV write and read
query: (200, [2])                                   # SQL++ against the same document
pools: 200   bucketconfig: 200                      # authenticated management
```

Three things this shows that the recipes depend on: the schema needs no extension and no
superuser (the role is `LOGIN` and owns the database, nothing else); the tuning file applies to a
stock PostgreSQL 17 without an unknown-setting error; and migrations plus seeding on a fresh
database produce a cluster that answers a client immediately.

Deliberately refusing to start is also exercised: a release started with neither TLS files nor
`CC_ALLOW_PLAINTEXT` exits with `No KV transport is enabled. Either configure TLS ... or set
CC_ALLOW_PLAINTEXT=true`, followed by the crash dump that any refused OTP boot produces. The
message is the part to read; the dump is the messenger.

### 8.9 Conformance

```bash
CONFORMANCE_PYTHON=/path/to/venv/bin/python make test-conformance KV_TARGET=127.0.0.1:11210
```

The suite is independent of the server implementation by construction (`conformance/tools/check_isolation.py`
enforces that), so a passing run is evidence about the wire, not about the code agreeing with
itself.

### 8.10 The packaged images, and the workflow that builds them

Three images were built with `podman` 5.4.2 and exercised here: the gateway, the PostgreSQL image
and the all-in-one.

```
$ podman build --network=host --format docker -f deployment/docker/postgres.Dockerfile -t ghcr.io/OWNER/couchcorner-postgres:0.13.0 .
$ podman create --name cc-pg-test ghcr.io/OWNER/couchcorner-postgres:0.13.0
$ podman start cc-pg-test
$ podman exec cc-pg-test psql -U postgres -c 'select name, setting from pg_settings where name in
    ($$shared_buffers$$,$$max_connections$$,$$synchronous_commit$$,$$random_page_cost$$) order by 1'
     name             | setting
 ---------------------+---------
  max_connections    | 200
  random_page_cost   | 1.1
  shared_buffers     | 262144        # 256MB, the container-sized file, not the 2GB host file
  synchronous_commit | on
```

Both smoke tests, against images built from these Dockerfiles:

```
$ deployment/docker/smoke-test.sh allinone ghcr.io/OWNER/couchcorner-allinone:0.13.0
[smoke] running ghcr.io/OWNER/couchcorner-allinone:0.13.0
[smoke] health ok
[smoke] KV set/get ok
[smoke] SQL++ ok
[smoke] management ok
[smoke] PASS: allinone image ghcr.io/OWNER/couchcorner-allinone:0.13.0

$ deployment/docker/smoke-test.sh gateway ghcr.io/OWNER/couchcorner:0.13.0 ghcr.io/OWNER/couchcorner-postgres:0.13.0
[smoke] running ghcr.io/OWNER/couchcorner-postgres:0.13.0 and ghcr.io/OWNER/couchcorner:0.13.0
[smoke] health ok
[smoke] KV set/get ok
[smoke] SQL++ ok
[smoke] management ok
[smoke] PASS: gateway image ghcr.io/OWNER/couchcorner:0.13.0
```

The all-in-one container keeps its data across a stop and a start, and stops cleanly rather than
looking killed:

```
$ podman run -d --name cc-eval -v cc-eval-data:/var/lib/postgresql/data \
    -e POSTGRES_PASSWORD=eval-secret -e CC_SEED_PASSWORD=eval-secret \
    -p 21210:11210 -p 28091:8091 -p 28093:8093 ghcr.io/OWNER/couchcorner-allinone:0.13.0
$ curl -fsS http://127.0.0.1:28091/couchcorner/v1/health
{"status":"ok","version":"7.6.0"}
set: 0
get: b'{"site":"indiranagar","bikes":7}'

$ podman stop cc-eval; podman inspect cc-eval --format 'exitcode={{.State.ExitCode}}'
exitcode=0

$ podman start cc-eval
after restart get: b'{"site":"indiranagar","bikes":7}'
query: (200, {..., 'results': [7], 'status': 'success'})
```

All three images carry the `HEALTHCHECK` they declare, which is the difference `--format docker`
makes:

```
$ podman create --name hc ghcr.io/OWNER/couchcorner-postgres:0.13.0 && podman inspect hc --format '{{.Config.Healthcheck.Test}}'
[CMD-SHELL pg_isready -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-postgres}" || exit 1]
```

The workflow itself is not taken on trust. Its `run:` blocks were executed locally with
`${{ … }}` interpolated the way Actions interpolates them, `pull_request` as the event so nothing
was pushed:

```
== plan ==            plan outputs: {'version': '0.13.0', 'image_base': 'owner/couchcorner',
                                     'tags': '0.13.0 sha-<12> main latest',
                                     'publish': 'false', 'platforms': 'linux/amd64'}
== image: gateway (deployment/docker/Dockerfile) ==   Build, Smoke test the gateway image, Summary
== image: database (deployment/docker/postgres.Dockerfile) ==  Build, Summary
== image: allinone (deployment/docker/allinone.Dockerfile) ==   Build, Smoke test the all-in-one image, Summary
== published-images ==  skipped: plan says publish='false'
workflow executed locally: OK
```

That run is what found the bug the file shipped with: the smoke steps read `CC_MULTI`, which only
existed because the build step had written it to `GITHUB_ENV`. Under `set -u` that is one lost
hop away from an unexplained failure, so each step now derives the answer from `PLATFORMS` itself.
`actionlint` (with `shellcheck` on every `run:` block) reports nothing.

What is **not** proven here, and should be read as an unknown until the first tagged release: the
`podman push`/`podman manifest push` legs, because this workstation has no registry credentials,
and the `linux/arm64` leg, which needs qemu emulation for the BEAM build. The manifest
mechanics that leg depends on were checked separately (`podman manifest create --amend` plus
`podman build --format docker --manifest` produces a list whose entries are docker-format
manifests, so the `HEALTHCHECK` survives into the published image).

The checkout was the first thing to fail in real use, before any of the steps above ran. It is
reproduced and fixed against a remote that is deliberately one push behind:

```
remote has:     5c7a6ae5e261f2ecea525dbc4dcc526b9e99167513e334109af4afaa2148aaea
run queued for: af3d068c7bebbcace49a430c33e5f194a3e2cfe4a487e98eee416b534a82a853

== what actions/checkout did: fetch the commit by hash ==
    fatal: git upload-pack: not our ref af3d068c7bebbcace49a430c33e5f194a3e2cfe4a487e98eee416b534a82a853
    fatal: remote error: upload-pack: not our ref af3d068c...
    exit: 128
```

GitHub words the same condition `couldn't find remote ref <sha>`; the cause is identical. With the
ref-based checkout and the resolve step (§6.3), against the same lagging remote:

```
== the runner, retrying the ref while the remote catches up ==
    attempt 1: 3e8d175b8f6a118e71f11bc40cd70af429cbe33ad2a581300dbf7111a810db0d is not here yet; fetching refs/heads/main again
    attempt 2: 3e8d175b8f6a118e71f11bc40cd70af429cbe33ad2a581300dbf7111a810db0d is not here yet; fetching refs/heads/main again
    attempt 3: ...
       f24e91c..d7705c9  main       -> origin/main
    queued:   3e8d175b8f6a118e71f11bc40cd70af429cbe33ad2a581300dbf7111a810db0d
    building: 3e8d175b8f6a118e71f11bc40cd70af429cbe33ad2a581300dbf7111a810db0d
    outputs: commit=3e8d175b8f6a... short=3e8d175b8f6a
```

Three cases were exercised against the real repository: the queued commit (`exit 0`, that commit),
an ancestor of `HEAD` (a warning, then `exit 0` building `HEAD`), and a commit that does not exist
(five attempts, then `::error::` and `exit 1`). A run that cannot see the commit it was queued for
says so; it no longer builds a tree nobody asked for, and it no longer fails with a message that
looks like the repository's fault.

The second checkout failure is about the object format, not the commit. A client whose repository
was created with SHA-1 and a server that stores SHA-256 objects cannot exchange a single packfile:

```
$ git init . && git remote add origin <sha256 server> && git fetch --depth=1 origin +refs/heads/main:refs/remotes/origin/main
fatal: mismatched algorithms: client sha1; server sha256

$ git config --global init.defaultObjectFormat sha256 && git init . && git fetch --depth=1 origin +refs/heads/main:refs/remotes/origin/main
workspace format: sha256
fetched: 40a2140 c1
```

The step in §6.3 reads the length of the server's object ids to decide which of the two to set, and
both outcomes were exercised: a SHA-256 server produced `init.defaultObjectFormat = sha256` in the
job's git configuration, and a route that cannot answer produced the warning and exited `0` in
under the thirty-second cap instead of hanging the job.

---

## 9. Operating it

### 9.1 Probes

| Probe | Endpoint | Success | Notes |
| --- | --- | --- | --- |
| Readiness / liveness | `GET /couchcorner/v1/health` (8091 or 18091) | `200` | Unauthenticated, no data. `503` while storage is unreachable. |
| Startup | same | `200` after first bind | Use `start_period` / `initialDelaySeconds` of 30–60 s: migrations and seeding run before the listener binds. |

Kubernetes:

```yaml
startupProbe:
  httpGet: {path: /couchcorner/v1/health, port: 18091, scheme: HTTPS}
  failureThreshold: 30
  periodSeconds: 2
readinessProbe:
  httpGet: {path: /couchcorner/v1/health, port: 18091, scheme: HTTPS}
  periodSeconds: 5
livenessProbe:
  httpGet: {path: /couchcorner/v1/health, port: 18091, scheme: HTTPS}
  periodSeconds: 10
  failureThreshold: 6
```

Do not make liveness depend on the database in a way that restarts the pod during a PostgreSQL
failover: a restart cannot fix a database, and it loses warm pools. If you need that separation,
point liveness at the TCP port and readiness at `/couchcorner/v1/health`.

### 9.2 Rolling restarts and upgrades

Gateways hold no state. Restart them one at a time; each one drains, reconnects, and returns to
rotation. Migrations run at boot under a transaction-scoped advisory lock, so several gateways
starting simultaneously apply them once and wait for the winner.

```bash
# systemd host
sudo systemctl restart couchcorner
# container
docker compose -f deployment/compose/compose.yaml up -d --no-deps couchcorner
```

A restart with a newer release is the upgrade path. Rolling back is starting the previous
release; the schema is forward-only, so a rollback across a schema change needs the database
restored too. Plan upgrades the way you plan any application that owns a schema.

### 9.3 Scaling

* **More gateways** for connection concurrency and CPU. Bound by §2.2.
* **Bigger PostgreSQL** for data, working set and query parallelism.
* **Nothing in CouchCorner** for sharding: a bucket is a namespace in one database.

If the client population is on one side of a load balancer, remember §2.4: advertise the load
balancer's name from every gateway, and keep the service ports identical across gateways.

### 9.4 Logs

The release logs to stdout, which systemd captures in the journal and a container runtime
captures as its log driver. Level is runtime-configurable:

```bash
CC_LOG_LEVEL=debug      # debug | info | warning | error; anything else refuses to boot
```

An unrecognised level is a startup error rather than a silent fallback: a deployment that asked
for `warning` and got `info` believes it is quieter than it is.

Log lines worth alerting on, because each one means a guarantee was not met rather than a request
that failed: `durability_impossible`, `migration failed`, `seed`, `CAS value space exhausted`,
`expiration sweep failed`.

### 9.5 Maintenance

* **Expiration**: a sweeper deletes physically expired rows in bounded batches
  (`CC_EXPIRATION_BATCH`, `CC_EXPIRATION_INTERVAL_MS`). Logical expiry is enforced on read
  regardless, so disabling the sweeper (`CC_EXPIRATION_ENABLED=false`) costs disk, not
  correctness. Do not run it on a read-only replica.
* **CAS blocks**: a gateway reserves `CC_CAS_BLOCK` tokens per database round trip. An unclean
  restart loses at most the unspent tail of a block, and those tokens are never reissued — gaps
  are safe, reuse is not.
* **Autovacuum**: leave PostgreSQL's defaults on. `cc_data.documents` is updated and deleted by
  workload; the §4.3 drop-in makes it more eager, which is what you want.
* **Backups**: `pg_dump --schema='cc_*'` or physical backups; after a restore, advance the CAS
  epoch (§3.7).

---

## 10. Failure modes

| Symptom | What is actually happening | What to do |
| --- | --- | --- |
| Health `503`, logs `database unavailable: …` | PostgreSQL refused a connection: wrong URL, wrong password, wrong TLS mode, or `max_connections` reached | Fix the URL first (`psql` with the same URL), then the budget |
| `FATAL 53300 sorry, too many clients already` | Gateways × pools exceeded `max_connections` | Count gateways, reduce pools, or raise the server limit. A pooler is not the fix for arithmetic |
| `sslmode=verify-full` fails but `require` works | The name you dialled is not in the certificate, or the CA is not the one in `sslrootcert` | Dial the certificate's name; use the RDS bundle |
| First request after boot is `401`, then works | You are running a release older than 0.13.0, where listeners bound before seeding | Upgrade; current releases seed before binding |
| Second gateway on one host dies with `the name couchcorner@host seems to be in use` | The release uses a short Erlang node name by default | `RELEASE_DISTRIBUTION=name`, `RELEASE_NODE=other@127.0.0.1`, distinct ports (§4.6) |
| Gateway boots, then exits with `No KV transport is enabled` (followed by a crash dump) | Production start with neither TLS files nor `CC_ALLOW_PLAINTEXT=true`. The dump is what a refused OTP boot always prints; the sentence above it is the diagnosis | Configure TLS, or set plaintext deliberately |
| Clients connect, then fail on refresh | The advertised host is not reachable from the client | Fix `CC_ADVERTISED_HOST`; it is what clients are told to dial |
| `durability_impossible` on writes | The application asks for `persist_to(2)`/`replicate_to(2)` and the profile is `single-primary` | Either the application does not need it, or the deployment needs replication and a profile that promises it |
| Import writes 0 documents and reports skipped | Documents already exist and the default is `ON CONFLICT DO NOTHING` | Re-import into an empty collection, or use the `:replace` option deliberately |
| Import refuses a chunk | A hash in the manifest does not match the file | Re-export; do not hand-edit the chunk |
| `CAS value space exhausted for epoch` | 2⁴⁸ tokens consumed in one epoch | Advance the epoch (§3.7) |

---

## 11. What is not in this release

Written down here so that nobody discovers it in an incident review.

* **Metrics.** 9090 is advertised in `nodes`/`nodesExt` (real 7.6 nodes report it) and nothing
  listens on it. There is no Prometheus endpoint and no `cc_*` metric family yet. Alert on the
  health endpoint, on PostgreSQL's own metrics, and on the log lines in §9.4.
* **DCP.** No online replication, so no shadow migration and no reverse migration. A cutover
  needs a write freeze (§7.6).
* **Mutation tokens to clients.** `cc_consistency` maintains sequences and `at_plus` internally,
  but responses do not yet carry a token in a framing extra, so the `seqno` HELLO feature is not
  granted. SDK code that requires tokens for durable writes is not supported.
* **Statistics, rebalance, XDCR, search, security administration** over the management API:
  `404`, deliberately not fabricated.
* **Admin console.** No LiveView UI; the management API and `psql` are the interface.
* **SDK transactions**, `MERGE`, per-request query memory quota, automatic indexing.
* **Client certificate authentication** on the gateway listeners.
* **A CLI.** There is no `couchcorner` operator command other than the release's own
  `start`/`stop`/`rpc`/`eval`.

---

## 12. Troubleshooting

| Message | Cause | Fix |
| --- | --- | --- |
| `(RuntimeError) DATABASE_URL is required` | No URL and no configured default | Set `DATABASE_URL`; it is the only mandatory setting |
| `unsupported database URL scheme` | `postgres:`/`postgresql:` only | Fix the scheme |
| `unsupported sslmode: "…"` | A mode libpq has that we do not, or a typo | Use one of `disable`, `allow`, `prefer`, `require`, `verify-ca`, `verify-full` |
| `sslmode=verify-full requires sslrootcert=…` | Verifying mode with no CA | Download the CA bundle and point at it |
| `CC_BIND_ADDRESS must be an IP address` | A hostname was given | Give an address; binding resolves nothing |
| `CC_AUTO_SEED=true requires CC_SEED_PASSWORD` | Seeding enabled without a password | Set it, or turn seeding off |
| `CC_LOG_LEVEL must be one of …` | Typo in the level | `debug`, `info`, `warning`, `error` |
| `default keyspace does not resolve` at boot | Migrations ran against a different database than the pools use | Check that `DATABASE_URL` is the same for both |
| `migration failed: …` at boot | Typically a permission problem: the role cannot create schemas | Make the role own the database (§4.2) |
| Empty response, connection reset on 11210 | Nothing is bound there: plaintext is off | Set `CC_ALLOW_PLAINTEXT=true` or use 11207 with TLS |
| `401` on every management call | Wrong credentials, or the user does not exist yet | Check `cc_security.users`; seed if empty |
| `403` on bucket creation | Authenticated, but not `cluster_admin` | Grant the role, or use an administrative user |
| `409` on bucket creation | The bucket already exists | Not an error; the endpoint is idempotent by refusal |

---

## Appendix A — environment reference

| Variable | Default | Meaning |
| --- | --- | --- |
| `DATABASE_URL` | — (required) | PostgreSQL URL, including `sslmode` |
| `CC_ALLOW_PLAINTEXT` | `false` | Start the plaintext listeners |
| `CC_BIND_ADDRESS` | `0.0.0.0` | Listen address for every listener |
| `CC_TLS_CERTFILE`, `CC_TLS_KEYFILE` | — | PEM certificate (with chain) and key; TLS listeners start only if both are set |
| `CC_KV_PORT`, `CC_KV_PLAINTEXT_PORT` | 11207, 11210 | KV listener ports |
| `CC_QUERY_PORT`, `CC_QUERY_PLAINTEXT_PORT` | 18093, 8093 | SQL++ listener ports |
| `CC_MANAGEMENT_PORT`, `CC_MANAGEMENT_PLAINTEXT_PORT` | 18091, 8091 | Management listener ports |
| `CC_ADVERTISED_HOST` | `127.0.0.1` | Address put in the cluster configuration for clients |
| `CC_NODE_NAME` | `couchcorner-1` | Logical node name in that document |
| `CC_POOL_KV`, `CC_POOL_QUERY`, `CC_POOL_ADMIN`, `CC_POOL_MIGRATION` | 32, 16, 4, 8 | Connection budget (§2.2) |
| `CC_AUTO_MIGRATE` | `false` | Apply pending migrations at boot |
| `CC_AUTO_SEED` | `false` | Create the first administrator at boot (needs `CC_SEED_PASSWORD`) |
| `CC_SEED_USERNAME`, `CC_SEED_PASSWORD`, `CC_SEED_ROLES` | `application`, —, `cluster_admin` | Who seeding creates |
| `CC_SEED_ROTATE` | `false` | Reset that user's password on boot |
| `CC_EXPIRATION_ENABLED`, `CC_EXPIRATION_INTERVAL_MS`, `CC_EXPIRATION_BATCH` | `true`, 5000, 1000 | Physical expiry sweeper |
| `CC_CAS_BLOCK` | `10000` | Tokens reserved per database round trip |
| `CC_DURABILITY_PROFILE` | `single-primary` | What the deployment promises (`synchronous-replica` also exists) |
| `CC_REFERENCE_PROFILE` | `couchbase-7.6` | Compatibility target |
| `CC_START_LISTENERS` | `true` | Bind listeners at all (off in tests) |
| `CC_ACCEPTORS`, `CC_MAX_CONNECTIONS`, `CC_MAX_INFLIGHT`, `CC_MAX_FRAME_BYTES` | 10, 10000, 128, 33554432 | Transport limits |
| `CC_MAX_CONCURRENT_QUERIES`, `CC_QUERY_TIMEOUT_MS` | 64, 75000 | Query service limits |
| `CC_LOG_LEVEL` | `info` | `debug`, `info`, `warning`, `error` |
| `RELEASE_NODE`, `RELEASE_DISTRIBUTION`, `RELEASE_COOKIE` | release defaults | Erlang node identity; needed for `rpc` and for two gateways per host |
| `CC_START_TREE` | `false` | Under `mix test` only: start the real supervision tree |

## Appendix B — command index

| Task | Command |
| --- | --- |
| Build a release | `MIX_ENV=prod mix release --overwrite` |
| Build the image | `docker build -f deployment/docker/Dockerfile -t couchcorner:0.13.0 .` |
| Start the compose stack | `docker compose -f deployment/compose/compose.yaml up -d --build` |
| Health | `curl -fsS http://HOST:8091/couchcorner/v1/health` |
| In-node status | `bin/couchcorner rpc 'IO.inspect(CouchCorner.Health.info())'` |
| Migrate by hand | `CC_AUTO_MIGRATE=true` on one start, or `mix cc.migrate` from a source checkout |
| Seed by hand | `mix cc.seed --username application` (prints a generated password once) |
| Two-gateway rehearsal | `make deployment-rehearsal` |
| TLS mode check | `./scripts/check_sslmode.sh` |
| Application workload | `make workload` |
| Conformance | `make test-conformance KV_TARGET=HOST:11210` |
| Import `cbexport` output | `python3 scripts/import_docs.py --source FILE --scope S --collection C …` |
| Backup | `pg_dump -Fc --schema='cc_*' couchcorner > dump` |
| Advance CAS epoch after restore | §3.7 |
