# ADR 0018: Management bootstrap serves the topology it already has

- Status: accepted
- Date: 2026-02-11
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Layer: L13 (`cc_management`, bootstrap subset)

## Context

An official SDK cannot talk to a Couchbase server without the management HTTP API. It fetches
the pool document, then bucket configuration, and reads the service ports out of `nodesExt`. The
KV and query ports are useless on their own: the client will never dial them until management has
told it they exist.

`cc_topology` already generated the bucket configuration and collection manifest for
`GET_CLUSTER_CONFIG` on the KV protocol. The question was whether the management layer should
generate its own documents, following the Couchbase HTTP shapes more closely.

## Decisions

### 1. One generator, two transports

`/pools`, `/pools/default`, bucket configuration and the manifest all come from
`CouchCorner.Topology`. The management layer parses paths, authenticates and serialises; it does
not build topology.

The alternative — a management-specific builder shaped for HTTP — is the one that drifts. The
KV refresh path and the bootstrap path would disagree about a bucket that was just created, and
the symptom would be an SDK with a stale or partial map and no error to explain it. Sharing the
generator makes disagreement impossible rather than unlikely.

`Topology.bucket_summary/1` is public for the same reason: the bucket list in `/pools/default`
and the list from `/pools/default/buckets` are the same document, so there is one function.

### 2. UIDs are strings, because the protocol says so

Scope and collection UIDs cross the KV protocol as decimal strings, and clients compare them as
strings. The management documents therefore also carry strings. A number here and a string there
would be "the same" in Couchbase's model and different in a client's comparison, which is exactly
the kind of bug that only appears after a manifest revision.

### 3. Authentication on every path, including `/pools`

There is no anonymous bootstrap. An unauthenticated request gets `401` with a Basic challenge,
and that includes `/pools`; the pool document names the buckets.

Read endpoints accept any authenticated user. Mutations require a role: bucket create and delete
need `cluster_admin`, scope and collection changes accept `bucket_admin`, since those roles
already imply the narrower ones. A denial is `403`, not `404` — the resource is not hidden from a
user who is allowed to know it exists.

### 4. Absent endpoints, not fabricated ones

Statistics, rebalance, search, XDCR and security administration return `404`. The specification is
explicit: do not return fictitious operational statistics to satisfy an administrative client. A
plausible `200` with zeros would be read as "the cluster is idle", which is a lie; a `404` is a
fact the client can act on.

The endpoints that do exist are exactly the ones whose data this server has: buckets, scopes,
collections, node ports and the manifest.

### 5. Creation is visible immediately

Every catalog mutation invalidates the topology cache for that bucket before responding. A
`POST /pools/default/buckets` followed by a bootstrap is a normal sequence in provisioning
scripts, and a one-second cache TTL must not turn it into a race.

## Consequences

* The bootstrap surface is testable without an SDK: the tests speak HTTP/1.1 over a socket and
  assert the documents, the status codes and the challenge. This is the same approach the
  conformance runner takes, for the same reason.
* An SDK that requires an endpoint outside this subset will fail at bootstrap with a `404`. That
  is visible and fixable; a fabricated response would fail later and stranger.
* The bridge from management to KV is a port number. If the advertised host is wrong, bootstrap
  fails even though both services are healthy — which is why the advertised host is configuration
  (ADR 0003) and not derived from the bind address.
* TLS on `18091` is wired but not exercised here; the development endpoint is plaintext, and
  `CC_ALLOW_PLAINTEXT` gates it as it does for KV and query.
* Statistics (Prometheus, `cc_telemetry`), RBAC administration and the console remain open work
  under L13.
