# Compatibility matrix

Everything here describes what CouchCorner attempts and what has been demonstrated. A feature
listed as supported must have at least one passing conformance case in `conformance/suites/`
and must appear in the release report. Nothing in this file is a Couchbase certification.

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
| C3 | Core SQL++ and secondary indexes | demonstrated for the P0 grammar |
| C4 | Certified enterprise workload | requires a design partner workload |
| C5 | Online migration and HA qualification | open |
| C6 | Transactions and replication compatibility | not implemented |

## Interfaces

| Port | Interface | State |
| --- | --- | --- |
| 11210 | KV, plaintext (development only) | implemented |
| 11207 | KV over TLS | implemented |
| 8091 | Management and discovery | implemented subset |
| 18091 | Management over TLS | implemented |
| 8093 | SQL++ query | implemented subset |
| 18093 | SQL++ query over TLS | implemented |
| 9090 | Prometheus metrics | implemented |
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

Grammar coverage is not semantic coverage. Each function in `cc_sqlpp` carries a
`missing_policy` and `null_policy`, and a function is only listed as supported when the
corresponding conformance cases pass.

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
