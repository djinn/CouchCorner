# **CouchCorner**

## **Complete Product and Engineering Specification**

**Version:** 1.0 Draft\
**Product:** CouchCorner\
**Interface engine:** Elixir / Erlang OTP\
**Storage engine:** PostgreSQL\
**Compatibility target:** Couchbase Server 7.6\
**Development methodology:** Compatibility-driven engineering\
**Deployment:** Self-hosted, on-premises and private cloud

## **1. Executive summary**

CouchCorner is an independently implemented Couchbase-compatible database server powered by PostgreSQL.

It enables organisations to migrate eligible Couchbase applications to PostgreSQL without rewriting their persistence layer, replacing their database SDKs or modifying supported SQL++ queries.

CouchCorner implements the Couchbase network protocols, application-visible database semantics, query language and management interfaces using Elixir. PostgreSQL provides storage, indexing, transactions, query execution, replication and durability.

The project has three inseparable deliverables:

| Deliverable             | Purpose                                             |
| ----------------------- | --------------------------------------------------- |
| CouchCorner Server      | Couchbase-compatible database runtime               |
| CouchCorner Conformance | Independent compatibility testing and certification |
| CouchCorner Migration   | Assessment, migration, verification and cutover     |

Conformance is developed before the server. Every implemented feature must demonstrate compatibility through repeatable tests against a reference Couchbase installation.

The long-term competitive advantage is not the protocol implementation. It is the accumulated, independently verifiable knowledge of Couchbase behaviour.

## **2. Product objectives**

### **2.1 Primary objectives**

- Enable endpoint-level migration of existing Couchbase applications.
- Support official, unmodified Couchbase SDKs.
- Preserve document semantics, query results, error behaviour and supported consistency guarantees.
- Reduce database licensing and operational expenditure.
- Consolidate operational databases onto PostgreSQL.
- Provide independently reproducible compatibility reports.
- Make migration measurable, predictable and reversible.
- Operate without mandatory proprietary infrastructure.

### **2.2 Non-objectives**

CouchCorner shall not:

- Develop a new storage engine.
- Fork PostgreSQL.
- Support additional database protocols.
- Introduce a proprietary query language.
- Require application developers to use a CouchCorner-specific SDK.
- Claim universal Couchbase compatibility without evidence.
- Reproduce Couchbase's internal architecture where external behaviour can be preserved differently.
- Introduce additional mandatory distributed infrastructure.

### **2.3 Product success criteria**

| Metric                             | Initial target                           |
| ---------------------------------- | ---------------------------------------- |
| Application business logic changes | Zero for certified workloads             |
| Critical workload compatibility    | 100%                                     |
| Supported-feature conformance      | 100%                                     |
| Three-year customer TCO reduction  | At least 30%                             |
| Migration payback period           | Under 12 months                          |
| Mandatory runtime components       | 2                                        |
| Acknowledged data loss             | Zero within certified durability profile |
| Production availability target     | 99.95%                                   |
| Production qualification soak test | 72 hours                                 |

These are acceptance targets, not existing product capabilities or measured results.

## **3. System architecture**

### **3.1 Architectural invariants**

The following requirements are mandatory:

1. PostgreSQL is the sole authoritative persistent database.
2. Elixir processes may cache state but must not become the sole owners of durable state.
3. Gateway instances must be replaceable without data migration.
4. Query execution must be pushed into PostgreSQL wherever possible.
5. All application-visible semantics must be independently tested.
6. Unsupported operations must fail explicitly.
7. No acknowledged operation may depend on an unpersisted Elixir message.
8. No unbounded queues, caches, tasks or connection pools.
9. No mandatory PostgreSQL extensions in the initial release.
10. No mandatory Redis, Kafka, RabbitMQ, Elasticsearch or external coordination service.

## **4. Technology stack**

| Layer                   | Technology                          |
| ----------------------- | ----------------------------------- |
| Interface runtime       | Elixir 1.18+ / compatible OTP       |
| TCP protocol            | Ranch                               |
| HTTP services           | Bandit / Plug                       |
| Management console      | Phoenix LiveView                    |
| PostgreSQL driver       | Postgrex                            |
| Connection management   | DBConnection                        |
| SQL++ lexer             | NimbleParsec                        |
| SQL++ parser            | Recursive descent and Pratt parsing |
| JSON                    | Jason                               |
| Ephemeral caching       | ETS                                 |
| Cryptography            | Erlang crypto                       |
| TLS                     | Erlang SSL                          |
| Supervision             | OTP                                 |
| Metrics                 | Telemetry / Prometheus              |
| Tracing                 | OpenTelemetry                       |
| Unit testing            | ExUnit                              |
| Property testing        | StreamData                          |
| Storage engine          | PostgreSQL 17+                      |
| Development deployment  | Docker Compose                      |
| Production distribution | Mix release / OCI image             |

Exact dependency versions must be pinned in the repository. Minimum versions above are proposed compatibility baselines.

Native extensions and NIFs may be introduced only after profiling establishes a measurable requirement.

## **5. Repository architecture**

Use a monorepo for server development and a separately executable conformance repository.

```
couchcorner/
├── SPECS.md
├── mix.exs
├── mix.lock
├── config/
├── apps/
│   ├── cc_core/
│   ├── cc_protocol/
│   ├── cc_topology/
│   ├── cc_auth/
│   ├── cc_kv/
│   ├── cc_sqlpp/
│   ├── cc_storage/
│   ├── cc_index/
│   ├── cc_consistency/
│   ├── cc_replication/
│   ├── cc_migration/
│   ├── cc_assessor/
│   ├── cc_management/
│   ├── cc_telemetry/
│   ├── cc_cli/
│   └── cc_web/
├── priv/
│   ├── migrations/
│   └── protocol/
├── deployment/
│   ├── docker/
│   ├── compose/
│   └── kubernetes/
├── benchmarks/
├── scripts/
├── docs/
├── LICENSE
└── SECURITY.md
```

```
couchcorner-conformance/
├── SPECS.md
├── sources.lock.yaml
├── upstream/
├── licenses/
├── adapters/
├── fixtures/
├── generators/
├── oracle/
├── suites/
├── chaos/
├── benchmarks/
├── reports/
├── compose.yaml
└── Makefile
```

The conformance repository must not import CouchCorner's internal implementation.

It must communicate with both Couchbase and CouchCorner through public interfaces.

## **6. Compatibility scope**

### **6.1 Reference server**

Initial reference target:

- Couchbase Server 7.6.x.
- Exact patch version pinned for each certification.
- Community or Enterprise reference environment according to feature availability and applicable licensing terms.
- Additional reference versions added through explicit certification profiles.

Do not infer compatibility with Couchbase 8.x or older releases from 7.6 test results.

### **6.2 SDK certification matrix**

| SDK                   | Priority |
| --------------------- | -------- |
| Python                | P0       |
| Java                  | P0       |
| Node.js               | P0       |
| Go                    | P0       |
| .NET                  | P1       |
| C/C++                 | P1       |
| PHP                   | P2       |
| Ruby                  | P2       |
| Spring Data Couchbase | P1       |
| Ottoman ODM           | P1       |
| Kafka Connector       | P2       |

Every certification must identify the exact SDK version, runtime version, server reference version and supported feature profile.

### **6.3 Compatibility levels**

| Level | Meaning                                             |
| ----- | --------------------------------------------------- |
| C0    | SDK connects and completes bootstrap                |
| C1    | Basic KV operations                                 |
| C2    | CAS, TTL, collections and subdocuments              |
| C3    | Core SQL++ and secondary indexes                    |
| C4    | Certified enterprise workload                       |
| C5    | Online migration and HA qualification               |
| C6    | Extended transactions and replication compatibility |

These are CouchCorner-defined certification levels, not official Couchbase certifications.

## **7. Network interfaces**

| Port  | Interface                        | Priority       |
| ----- | -------------------------------- | -------------- |
| 11210 | Unencrypted KV                   | P0 development |
| 11207 | TLS KV                           | P0             |
| 8091  | Management and discovery         | P0 development |
| 18091 | TLS management                   | P0             |
| 8093  | SQL++ query                      | P0 development |
| 18093 | TLS SQL++ query                  | P0             |
| 8094  | Search compatibility             | P2             |
| 18094 | TLS search compatibility         | P2             |
| 9090  | Prometheus metrics, configurable | P0             |

Production deployments must disable plaintext database interfaces by default.

The SDK connection string should require only endpoint and necessary credential or certificate configuration changes.

```
from couchbase.cluster import Clusterfrom couchbase.auth import PasswordAuthenticatorfrom couchbase.options import ClusterOptionsauth = PasswordAuthenticator("application", password)cluster = Cluster(    "couchbases://couchcorner.example.com",    ClusterOptions(auth))bucket = cluster.bucket("customers")collection = bucket.default_collection()collection.upsert("customer-001", {"name": "Alice"})result = collection.get("customer-001")
```

No CouchCorner-specific client dependency is permitted.

## **8. Binary protocol engine**

### **8.1 Responsibilities**

`cc_protocol` implements:

- TCP connection lifecycle.
- Standard and flexible binary framing.
- Request decoding and response encoding.
- Feature negotiation.
- Authentication exchange.
- Request correlation.
- Request pipelining.
- Error mapping.
- Datatype handling.
- Compression negotiation.
- Protocol-level resource limits.

### **8.2 Standard binary header**

24-byte standard binary protocol header

Magic

1 bytes

Opcode

1 bytes

Key length

2 bytes

Extras

1 bytes

Datatype

1 bytes

vBucket/status

2 bytes

Body length

4 bytes

Opaque

4 bytes

CAS

8 bytes

Extras + Key + Value

Variable-length body

Flexible framing must be handled separately. The decoder must validate the negotiated protocol before interpreting frame-specific fields.

### **8.3 Required operation families**

| Family         | Operations                                       | Priority |
| -------------- | ------------------------------------------------ | -------- |
| Bootstrap      | HELLO, SELECT_BUCKET, GET_CLUSTER_CONFIG         | P0       |
| Authentication | SASL_LIST_MECHS, SASL_AUTH, SASL_STEP            | P0       |
| Diagnostics    | NOOP, VERSION, GET_ERROR_MAP                     | P0       |
| Reads          | GET, GET variants                                | P0       |
| Writes         | SET, ADD, REPLACE, DELETE                        | P0       |
| Counters       | INCREMENT, DECREMENT                             | P0       |
| Expiration     | TOUCH, GET_AND_TOUCH                             | P0       |
| Collections    | Manifest, collection ID resolution               | P0       |
| Subdocuments   | Single and multi-path operations                 | P0       |
| Locking        | GET_LOCKED, UNLOCK                               | P1       |
| Durability     | Flexible framing and supported sync-write levels | P0/P1    |
| Range scans    | Create, continue, cancel                         | P1       |
| Streaming      | DCP consumer and producer operations             | P1/P2    |

Flexible framing required by certified SDK operations is P0. Unsupported framing features must not be advertised.

### **8.4 Protocol acceptance requirements**

- Preserve opaque request identifiers.
- Correctly process fragmented frames.
- Correctly process multiple frames in one TCP packet.
- Reject malformed body lengths.
- Reject unsupported opcodes with compatible status codes.
- Enforce maximum frame and decompression sizes.
- Support pipelining without losing request correlation.
- Preserve required ordering guarantees.
- Never allow malformed traffic to crash unrelated connections.

### **8.5 Elixir interface**

```
defmodule CouchCorner.Protocol do
  @callback decode(binary(), map()) ::
    {:ok, struct(), binary()}
    | {:incomplete, non_neg_integer()}
    | {:error, term()}

  @callback encode(struct(), map()) ::
    {:ok, iodata()} | {:error, term()}
end
```

All protocol structures must use bounded, validated fields. Untrusted input must never be converted into dynamically created Erlang atoms.

## **9. Virtual cluster topology**

CouchCorner presents a logical Couchbase cluster independently of PostgreSQL's physical layout.

### **9.1 Requirements**

- Implement the reference server's supported key hashing algorithm.
- Support a default 1,024-vBucket logical topology where appropriate.
- Maintain stable bucket and collection identifiers.
- Persist cluster configuration revisions.
- Advertise reachable gateway endpoints.
- Support SDK configuration refresh.
- Return compatible routing errors.
- Support alternate addresses for container and Kubernetes deployments.
- Recover gateway topology following instance termination.

Logical vBuckets shall not determine physical PostgreSQL partition counts.

### **9.2 Topology profiles**

| Profile     | Configuration                                |
| ----------- | -------------------------------------------- |
| Development | One gateway, one PostgreSQL instance         |
| Standard    | Two gateways, PostgreSQL primary and standby |
| Enterprise  | Multiple gateways, managed PostgreSQL HA     |

Only advertise replica and durability capabilities supported by the active deployment.

## **10. PostgreSQL storage engine**

### **10.1 Storage model**

PostgreSQL shall provide all persistent document storage, metadata, migration checkpoints and transactional coordination.

| Couchbase concept         | PostgreSQL representation        |
| ------------------------- | -------------------------------- |
| Cluster                   | PostgreSQL database              |
| Bucket                    | Catalog entity                   |
| Scope                     | Catalog entity                   |
| Collection                | Catalog entity                   |
| Document key              | BYTEA                            |
| JSON document             | JSONB                            |
| Original document payload | BYTEA                            |
| Binary document           | BYTEA                            |
| CAS                       | Unsigned 64-bit-compatible token |
| Expiration                | TIMESTAMPTZ                      |
| Extended attributes       | JSONB                            |
| Secondary index           | PostgreSQL index                 |
| Mutation sequence         | Durable sequence metadata        |
| Replication checkpoint    | Transactional catalog record     |

### **10.2 Database schemas**

```
CREATE SCHEMA cc_catalog;
CREATE SCHEMA cc_data;
CREATE SCHEMA cc_security;
CREATE SCHEMA cc_migration;
CREATE SCHEMA cc_system;
```

### **10.3 Catalog tables**

```
CREATE TABLE cc_catalog.buckets (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name TEXT NOT NULL UNIQUE,
    bucket_type TEXT NOT NULL DEFAULT 'couchbase',
    max_ttl_seconds BIGINT NOT NULL DEFAULT 0,
    manifest_uid NUMERIC(20,0) NOT NULL DEFAULT 0,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE cc_catalog.scopes (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    bucket_id BIGINT NOT NULL
        REFERENCES cc_catalog.buckets(id),
    protocol_uid BIGINT NOT NULL,
    name TEXT NOT NULL,
    UNIQUE (bucket_id, name),
    UNIQUE (bucket_id, protocol_uid)
);

CREATE TABLE cc_catalog.collections (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    scope_id BIGINT NOT NULL
        REFERENCES cc_catalog.scopes(id),
    bucket_id BIGINT NOT NULL
        REFERENCES cc_catalog.buckets(id),
    protocol_uid BIGINT NOT NULL,
    name TEXT NOT NULL,
    max_ttl_seconds BIGINT,
    UNIQUE (scope_id, name),
    UNIQUE (bucket_id, protocol_uid)
);
```

The production schema must additionally enforce consistency between bucket and scope relationships, identifier lifecycle rules and collection deletion semantics.

### **10.4 Document storage**

```
CREATE TABLE cc_data.documents (
    collection_id BIGINT NOT NULL,
    document_key BYTEA NOT NULL,
    vbucket SMALLINT NOT NULL,

    body_json JSONB,
    body_raw BYTEA NOT NULL,

    datatype SMALLINT NOT NULL DEFAULT 0,
    flags BIGINT NOT NULL DEFAULT 0,

    cas NUMERIC(20,0) NOT NULL,
    expires_at TIMESTAMPTZ,

    xattrs JSONB NOT NULL DEFAULT '{}',

    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    PRIMARY KEY (collection_id, document_key),

    CHECK (cas >= 0),
    CHECK (cas <= 18446744073709551615),
    CHECK (flags >= 0),
    CHECK (flags <= 4294967295)
) PARTITION BY HASH (collection_id, document_key);
```

Start with 16 physical partitions.

```
DO $$
BEGIN
    FOR i IN 0..15 LOOP
        EXECUTE format(
            'CREATE TABLE cc_data.documents_p%s
             PARTITION OF cc_data.documents
             FOR VALUES WITH (MODULUS 16, REMAINDER %s)',
             i, i
        );
    END LOOP;
END $$;
```

Partitioning by both collection and document key distributes large collections across physical partitions. The trade-off is that collection-wide queries may need to scan multiple partitions.

Benchmark this layout against:

- Unpartitioned shared tables.
- Collection-based partitioning.
- Dedicated tables for large collections.
- Combined collection and key partitioning.

Do not freeze the physical layout until representative workloads have been measured.

### **10.5 Dual document representation**

CouchCorner shall preserve both the original payload and a queryable representation.

| Representation | Purpose                       |
| -------------- | ----------------------------- |
| `body_raw`     | KV payload fidelity           |
| `body_json`    | SQL++ execution and indexing  |
| `xattrs`       | Extended metadata             |
| `datatype`     | Protocol datatype information |
| `flags`        | SDK transcoder metadata       |

PostgreSQL JSONB does not preserve every property of the original JSON encoding.

Raw storage is necessary for binary documents and exact payload retrieval. JSONB is necessary for efficient native query execution.

Both representations must be updated atomically.

If a valid Couchbase document cannot be represented in JSONB, CouchCorner must preserve it as raw data and explicitly reject unsupported query operations involving that document. It must not silently alter its contents.

### **10.6 Storage invariants**

- A document mutation either commits completely or has no effect.
- Failed mutations do not change CAS.
- Expired documents remain logically invisible.
- Collection deletion invalidates the correct namespace.
- Document keys remain byte-preserving.
- Binary payloads are never coerced into JSON.
- No user-controlled SQL interpolation.
- No unbounded collection materialisation in Elixir.
- Internal storage tables cannot be modified by ordinary application credentials.

## **11. Key-value engine**

### **11.1 Required operations**

| Operation            | PostgreSQL implementation    |
| -------------------- | ---------------------------- |
| GET                  | Indexed primary-key lookup   |
| EXISTS               | Indexed existence check      |
| INSERT               | Atomic conditional insert    |
| UPSERT               | INSERT ON CONFLICT           |
| REPLACE              | Conditional UPDATE           |
| REMOVE               | Conditional DELETE           |
| TOUCH                | Expiration update            |
| GET_AND_TOUCH        | UPDATE RETURNING             |
| INCREMENT            | Atomic numeric mutation      |
| DECREMENT            | Atomic numeric mutation      |
| CAS mutation         | Conditional mutation         |
| Subdocument mutation | Atomic row-level transaction |

Expired records must be treated as absent where required by Couchbase semantics, including insert operations encountering physically present but logically expired records.

### **11.2 Storage adapter**

```
defmodule CouchCorner.Storage do
  @callback get(namespace(), binary(), map()) ::
    {:ok, document()} | {:error, term()}

  @callback insert(namespace(), binary(), binary(), map()) ::
    {:ok, mutation_result()} | {:error, term()}

  @callback upsert(namespace(), binary(), binary(), map()) ::
    {:ok, mutation_result()} | {:error, term()}

  @callback replace(namespace(), binary(), binary(), map()) ::
    {:ok, mutation_result()} | {:error, term()}

  @callback remove(namespace(), binary(), map()) ::
    {:ok, mutation_result()} | {:error, term()}

  @callback mutate_in(namespace(), binary(), list(), map()) ::
    {:ok, mutation_result()} | {:error, term()}
end
```

The interface above is a proposed behaviour contract. Concrete types must be defined in `cc_core`.

### **11.3 CAS implementation**

CAS tokens must:

- Be opaque to clients.
- Change after successful mutations where required.
- Remain unchanged after rejected mutations.
- Support atomic comparison.
- Remain valid across gateway restarts.
- Avoid unsafe reuse after failover and restoration.

Use a durable token allocation strategy. Do not use local Elixir process counters.

```
UPDATE cc_data.documents
SET
    body_raw = $1,
    body_json = $2,
    cas = $3,
    updated_at = clock_timestamp()
WHERE collection_id = $4
  AND document_key = $5
  AND cas = $6
  AND (
      expires_at IS NULL
      OR expires_at > clock_timestamp()
  )
RETURNING cas;
```

A zero-row result requires atomic classification of missing-document and CAS-mismatch conditions.

The example is illustrative; the final implementation must handle classification without introducing a race.

### **11.4 Expiration engine**

Support:

- Relative expiration.
- Absolute expiration.
- Bucket maximum TTL.
- Collection maximum TTL.
- Expiration preservation.
- Document touch.
- Expired-document replacement.
- Expiration during concurrent access.
- Expiration visibility in SQL++ queries.

Physical cleanup is asynchronous. Logical expiration is enforced synchronously.

```
CREATE INDEX documents_expiration_idx
ON cc_data.documents (expires_at)
WHERE expires_at IS NOT NULL;
```

The cleanup worker must delete expired documents in bounded batches, with configurable rate limits and transaction sizes.

### **11.5 Counter semantics**

Counters require separate treatment from ordinary JSON numeric fields.

Implement reference-compatible:

- Initial counter creation.
- Unsigned numeric representation.
- Increment overflow behaviour.
- Decrement underflow behaviour.
- Invalid counter-value errors.
- Concurrent counter operations.
- Expiration handling.

Counter operations must be atomic across multiple gateway instances.

## **12. Subdocument engine**

`cc_kv` shall implement a dedicated subdocument path parser and mutation planner.

| Operation           | Priority |
| ------------------- | -------- |
| GET path            | P0       |
| EXISTS path         | P0       |
| GET_COUNT           | P0       |
| DICT_ADD            | P0       |
| DICT_UPSERT         | P0       |
| REPLACE             | P0       |
| REMOVE              | P0       |
| ARRAY_PUSH_LAST     | P0       |
| ARRAY_PUSH_FIRST    | P0       |
| ARRAY_INSERT        | P0       |
| ARRAY_ADD_UNIQUE    | P0       |
| COUNTER             | P0       |
| Multi-path lookup   | P0       |
| Multi-path mutation | P0       |
| Extended attributes | P1       |
| Macro expansion     | P1       |

Path parsing must support escaped identifiers, nested objects, array positions and compatible path validation.

### **Atomic multi-path mutation**

No partially applied subdocument mutation may become visible.

## **13. SQL++ compiler**

The SQL++ compiler is the largest functional component of CouchCorner.

It must reproduce externally observable SQL++ semantics while allowing PostgreSQL to perform physical execution.

### **13.1 Compiler pipeline**

Regular-expression substitution is not an acceptable compiler architecture.

### **13.2 Compiler directory structure**

```
cc_sqlpp/
├── lib/
│   ├── lexer.ex
│   ├── parser.ex
│   ├── ast/
│   ├── semantic/
│   │   ├── resolver.ex
│   │   ├── type_system.ex
│   │   ├── authorization.ex
│   │   └── missing.ex
│   ├── planner/
│   ├── compiler/
│   │   ├── select.ex
│   │   ├── expressions.ex
│   │   ├── joins.ex
│   │   ├── aggregates.ex
│   │   ├── mutations.ex
│   │   └── functions.ex
│   ├── executor.ex
│   ├── result_encoder.ex
│   └── errors.ex
└── test/
```

### **13.3 Language coverage**

| Feature                  | Priority |
| ------------------------ | -------- |
| SELECT                   | P0       |
| SELECT RAW / VALUE       | P0       |
| SELECT DISTINCT          | P0       |
| WHERE                    | P0       |
| USE KEYS                 | P0       |
| META().id                | P0       |
| Nested field access      | P0       |
| Named parameters         | P0       |
| Positional parameters    | P0       |
| ORDER BY                 | P0       |
| LIMIT / OFFSET           | P0       |
| GROUP BY / HAVING        | P0       |
| COUNT / SUM / AVG        | P0       |
| MIN / MAX                | P0       |
| IS NULL / IS MISSING     | P0       |
| ANY / EVERY              | P0       |
| UNNEST                   | P0       |
| INSERT / UPSERT          | P0       |
| UPDATE / DELETE          | P0       |
| Basic ANSI JOIN          | P0       |
| CREATE / DROP INDEX      | P0       |
| PREPARE / EXECUTE        | P0       |
| LET / LETTING            | P1       |
| MERGE                    | P1       |
| NEST                     | P1       |
| Correlated subqueries    | P1       |
| Window functions         | P1       |
| Common table expressions | P1       |
| User-defined functions   | P2       |

P0 means required for the initial certified workload profile, not every conceivable variation of the listed grammar.

### **13.4 Semantic type system**

SQL++ differentiates between MISSING and NULL. PostgreSQL distinguishes SQL NULL, JSON null and absent JSON properties differently.

CouchCorner must model these distinctions explicitly.

| SQL++ type | Internal representation             |
| ---------- | ----------------------------------- |
| MISSING    | Explicit presence marker            |
| NULL       | JSON null                           |
| BOOLEAN    | Boolean                             |
| NUMBER     | Compatible numeric value            |
| STRING     | Text                                |
| ARRAY      | JSONB array                         |
| OBJECT     | JSONB object                        |
| BINARY     | Binary value or compatible metadata |

The compiler must account for type and presence during:

- Equality and comparison.
- Boolean evaluation.
- Arithmetic.
- Function execution.
- Array traversal.
- Aggregation.
- Projection.
- Sorting.
- Grouping.
- Join predicates.

Do not implement MISSING as ordinary SQL NULL.

### **13.5 Function registry**

Every supported SQL++ function must have a registered implementation.

```
%{
  name: "LOWER",
  arity: 1,
  category: :string,
  priority: :p0,
  compiler: CouchCorner.SQLPP.Functions.Lower,
  missing_policy: :reference_defined,
  null_policy: :reference_defined,
  deterministic: true
}
```

The registry shall generate:

- Supported-function documentation.
- Compiler dispatch.
- Conformance test requirements.
- Unsupported-feature diagnostics.
- Assessor compatibility reports.

### **13.6 Query translation example**

Original SQL++:

```
SELECT META(c).id, c.name, c.city
FROM `customers`.inventory.profiles AS c
WHERE c.city = $city
  AND c.age >= $age
ORDER BY c.age DESC
LIMIT 20;
```

Illustrative generated PostgreSQL:

```
SELECT jsonb_build_object(
    'id', convert_from(document_key, 'UTF8')
)
||
CASE
    WHEN body_json ? 'name'
    THEN jsonb_build_object('name', body_json->'name')
    ELSE '{}'::jsonb
END
||
CASE
    WHEN body_json ? 'city'
    THEN jsonb_build_object('city', body_json->'city')
    ELSE '{}'::jsonb
END
FROM cc_data.documents
WHERE collection_id = $1
  AND body_json->'city' = to_jsonb($2::text)
  AND jsonb_typeof(body_json->'age') = 'number'
  AND body_json->'age' >= to_jsonb($3::numeric)
  AND (
      expires_at IS NULL
      OR expires_at > statement_timestamp()
  )
ORDER BY body_json->'age' DESC
LIMIT 20;
```

The example demonstrates missing-field projection and parameterised execution. Full mixed-type comparison, collation and metadata semantics require further compiler implementation.

### **13.7 Query execution restrictions**

- PostgreSQL executes joins, sorting, aggregation and filtering.
- Elixir may perform bounded result shaping.
- Unsupported expressions return explicit errors.
- User-provided identifiers must be resolved through the catalog.
- Queries must have execution deadlines.
- Cancellation must propagate to PostgreSQL.
- Large results must be streamed.
- Query execution must not exhaust KV connection pools.

### **13.8 Prepared statements**

Prepared statements must support:

- Stable query identifiers.
- Named and positional parameters.
- Namespace-aware caching.
- Authorization-aware execution.
- Schema and index invalidation.
- Bounded cache size.
- Configurable expiration.
- Compatible SDK retry behaviour.

Prepared statements must not permit privilege escalation through cached plans.

## **14. SQL++ HTTP interface**

Implement the Couchbase query endpoint:

```
POST /query/service
```

Supported request parameters shall include the applicable subset of:

| Parameter         | Priority |
| ----------------- | -------- |
| statement         | P0       |
| prepared          | P0       |
| args              | P0       |
| Named parameters  | P0       |
| timeout           | P0       |
| readonly          | P0       |
| query_context     | P0       |
| client_context_id | P0       |
| scan_consistency  | P0       |
| scan_vectors      | P1       |
| metrics           | P0       |
| profile           | P1       |

Example response:

```
{
  "requestID": "request-uuid",
  "clientContextID": "client-request-123",
  "results": [
    {
      "name": "Alice",
      "city": "Melbourne"
    }
  ],
  "status": "success",
  "metrics": {
    "elapsedTime": "2.4ms",
    "executionTime": "1.9ms",
    "resultCount": 1
  }
}
```

Errors must include compatible codes and categories. Error text should be sufficiently compatible for supported SDK behaviour, without exposing PostgreSQL internals.

## **15. Index management**

### **15.1 Index mapping**

| Couchbase index   | PostgreSQL implementation                          |
| ----------------- | -------------------------------------------------- |
| Primary index     | Collection access path                             |
| Secondary index   | Expression B-tree                                  |
| Composite index   | Composite expression index                         |
| Conditional index | Partial index                                      |
| Array index       | GIN or specialised expression strategy             |
| Descending index  | Ordered B-tree                                     |
| Covering index    | Expression index with appropriate included columns |
| Full-text index   | PostgreSQL FTS, P2                                 |
| Vector index      | Optional pgvector, P2                              |

### **15.2 Index catalog**

Store:

- Original SQL++ definition.
- Normalised index AST.
- Collection identifier.
- Generated PostgreSQL DDL.
- Physical index identifiers.
- Build state.
- Compatibility status.
- Storage consumption.
- Usage statistics.
- Last validation result.

### **15.3 Index correctness**

The compiler and index manager must share expression-generation logic.

An index is not considered supported merely because `CREATE INDEX` succeeds.

Certification requires:

1. Correct index creation.
2. Correct query results before and after creation.
3. Appropriate index eligibility.
4. Correct behaviour during concurrent mutations.
5. Correct deletion and rebuild behaviour.
6. Correct metadata visibility.

For partitioned PostgreSQL tables, concurrent index construction must account for partition-level restrictions. Build indexes on individual partitions and attach them where appropriate.

### **15.4 Query optimisation**

CouchCorner shall use PostgreSQL's native optimizer rather than developing an independent cost-based optimizer.

Provide a diagnostics interface exposing:

```
Original SQL++ statement
    ↓
Normalised AST
    ↓
Generated PostgreSQL SQL
    ↓
PostgreSQL execution plan
    ↓
Execution and encoding metrics
```

## **16. Authentication and authorization**

### **16.1 Authentication**

Support the SASL mechanisms required by certified Couchbase SDKs.

| Mechanism                   | Priority |
| --------------------------- | -------- |
| PLAIN over TLS              | P0       |
| SCRAM-SHA-256               | P0       |
| SCRAM-SHA-512               | P1       |
| Client certificates         | P1       |
| LDAP integration            | P2       |
| External identity providers | P2       |

Never advertise an authentication mechanism that is not fully implemented.

### **16.2 Authorization model**

Support permissions at:

- Cluster level.
- Bucket level.
- Scope level.
- Collection level.
- Query operation level.
- Administrative operation level.

Initial role families shall include compatible subsets of data reader, data writer, query reader, query mutation, index administrator and cluster administrator.

### **16.3 Credential handling**

- No plaintext password storage.
- Use mechanism-appropriate salted password verifiers.
- No credentials in logs.
- No credentials in command-line arguments.
- Configurable authentication rate limits.
- Configurable certificate rotation.
- Administrative credentials isolated from application credentials.

### **16.4 Authorization enforcement**

Every resolved namespace in a query must be authorised.

This includes joins, subqueries, prepared statements and mutation targets.

An application must never gain access to another collection through generated SQL, index metadata, diagnostics or query error responses.

## **17. Consistency and durability**

CouchCorner must distinguish between database commit, replication acknowledgement and client-visible consistency.

PostgreSQL's durability model is not identical to Couchbase's.

| Capability                  | Implementation strategy                                 |
| --------------------------- | ------------------------------------------------------- |
| Basic mutation              | PostgreSQL durable commit                               |
| Majority durability         | Certified synchronous replication profile               |
| Majority and persist active | Certified local persistence and replica acknowledgement |
| Persist to majority         | Certified remote persistence profile                    |
| Request-plus                | Appropriate primary database visibility                 |
| At-plus                     | Logical mutation-token tracking                         |
| Replica reads               | Deferred until certified                                |
| SDK mutation tokens         | Durable logical sequence metadata                       |

The exact mapping must be validated against each supported Couchbase durability contract.

### **17.1 Mutation tokens**

Persist logical metadata representing:

- Bucket identifier.
- vBucket identifier.
- vBucket generation or UUID.
- Mutation sequence.
- Commit visibility.

Sequence allocation and mutation persistence must remain consistent under concurrent transactions.

A PostgreSQL sequence alone does not guarantee commit ordering.

### **17.2 Ambiguous writes**

If a connection fails after PostgreSQL commits but before the client receives acknowledgement, CouchCorner must return or permit the SDK to infer the appropriate ambiguous outcome.

It must not blindly retry non-idempotent operations.

### **17.3 Transactions**

Full Couchbase SDK transaction compatibility is P1.

It requires reproducing:

- Transaction metadata.
- Staged document mutations.
- Transaction identifiers.
- Conflict detection.
- Commit and rollback.
- Transaction expiration.
- Cleanup.
- SDK retry semantics.

Native PostgreSQL transactions are necessary but insufficient.

## **18. OTP runtime architecture**

```
CouchCorner.Supervisor
│
├── Configuration
├── Storage.Supervisor
│   ├── KVPool
│   ├── QueryPool
│   ├── AdminPool
│   └── MigrationPool
├── Topology.Supervisor
│   ├── Registry
│   └── ManifestCache
├── Protocol.Supervisor
│   ├── TCPListener
│   └── TLSListener
├── Query.Supervisor
│   ├── HTTPListener
│   └── PreparedStatementCache
├── Consistency.Supervisor
├── Maintenance.Supervisor
│   ├── ExpirationWorker
│   └── IndexWorker
├── Migration.Supervisor
├── Telemetry.Supervisor
└── Management.Endpoint
```

### **18.1 Process ownership**

| Responsibility         | OTP mechanism                    |
| ---------------------- | -------------------------------- |
| Client connection      | Connection process               |
| Concurrent execution   | Bounded supervised tasks         |
| Metadata cache         | ETS                              |
| Lifecycle coordination | GenServer                        |
| Background maintenance | Supervised workers               |
| Migration jobs         | DynamicSupervisor                |
| Request cancellation   | Registry and monitored processes |
| PostgreSQL connections | DBConnection                     |

Do not create a GenServer per document or route all mutations through a single global GenServer.

PostgreSQL must arbitrate persistent concurrency.

### **18.2 Connection pooling**

Initial configurable pool defaults:

| Pool       | Connections per gateway |
| ---------- | ----------------------- |
| KV         | 32                      |
| Query      | 16                      |
| Management | 4                       |
| Migration  | 8                       |
| Total      | 60                      |

These are starting values, not universal sizing recommendations.

The aggregate connection budget across all gateways must remain within PostgreSQL's configured capacity.

### **18.3 Backpressure**

Enforce:

- Maximum outstanding requests per connection.
- Maximum global concurrent requests.
- Maximum query concurrency.
- Maximum frame size.
- Maximum buffered socket bytes.
- Maximum decompressed payload size.
- Maximum prepared statement cache size.
- Maximum query compilation time.
- Maximum migration throughput.
- Connection acquisition deadlines.

Slow consumers must not create unbounded BEAM mailboxes.

### **18.4 Cache policy**

ETS may cache:

- Collection manifests.
- Cluster configuration.
- Role metadata.
- Compiled query plans.
- Index metadata.

Document caching is excluded from the initial release.

A second document cache would introduce another consistency problem before the first one has been solved.

## **19. Management API**

Implement the subset of Couchbase management endpoints required for SDK bootstrap, administration and migration.

| Endpoint family          | Priority |
| ------------------------ | -------- |
| `/pools`                 | P0       |
| `/pools/default`         | P0       |
| `/pools/default/buckets` | P0       |
| Bucket configuration     | P0       |
| Collection manifests     | P0       |
| Scope management         | P0       |
| Collection management    | P0       |
| Node discovery           | P0       |
| RBAC management          | P0       |
| Index metadata           | P0       |
| Statistics               | P1       |
| Rebalance management     | P1       |
| Search management        | P2       |

Exact methods, paths, response schemas and error behaviour must be derived from public documentation and independently verified protocol interactions.

CouchCorner-specific administrative APIs shall use a separate namespace:

```
/couchcorner/v1/
```

Do not return fictitious Couchbase operational statistics merely to satisfy an administrative client.

## **20. Management console**

Use Phoenix LiveView. Avoid a separate frontend application.

### **CouchCorner**

Healthy

Proposed console using synthetic data

Operations/sec

# **12,842**

KV p99 latency

# **6.4 ms**

Documents

# **84.2M**

Active connections

# **1,284**

#### **Service health**

KV protocol engine

Running

SQL++ compiler

Running

PostgreSQL primary

Running

Expiration worker

Running

Compatibility monitor

Running

#### **Collections**

customers

12.8M documents

inventory

42.1M documents

orders

29.3M documents

### **20.1 Console modules**

| Module           | Function                             |
| ---------------- | ------------------------------------ |
| Dashboard        | Health, latency and throughput       |
| Explorer         | Buckets, scopes and collections      |
| Document browser | Document retrieval and editing       |
| Query workbench  | SQL++, generated SQL and EXPLAIN     |
| Index manager    | Definitions, progress and usage      |
| Security         | Users, roles and permissions         |
| Migration        | Import, checkpoints and verification |
| Compatibility    | Supported and unsupported features   |
| Cost analysis    | Existing and projected TCO           |
| Diagnostics      | Logs, traces and execution plans     |

The console is P1. Core SDK compatibility takes precedence.

# **Part II: Migration and commercial qualification**

## **21. CouchCorner Assessor**

The assessor is an independently deployable, read-only workload discovery and migration qualification tool.

It should be the first publicly released CouchCorner product.

### **21.1 Discovery inputs**

| Input                         | Purpose                         |
| ----------------------------- | ------------------------------- |
| Management APIs               | Cluster and namespace inventory |
| Index definitions             | Index compatibility             |
| Query statistics              | SQL++ feature usage             |
| SDK dependencies              | Client compatibility            |
| Application repositories      | Static operation discovery      |
| Diagnostic logs               | Runtime behaviour               |
| Document metadata             | Storage sizing                  |
| Approved workload captures    | Actual operation distribution   |
| Infrastructure configuration  | Existing capacity               |
| Licensing and operating costs | TCO calculation                 |

The assessor must run inside the customer's environment.

No document payloads, query literals or credentials shall leave that environment by default.

### **21.2 Static application analysis**

Support initial analysis of:

| Language                | Detection targets          |
| ----------------------- | -------------------------- |
| Java                    | Couchbase SDK, Spring Data |
| Python                  | Couchbase SDK operations   |
| JavaScript / TypeScript | Node SDK, Ottoman          |
| Go                      | gocb operations            |
| C#                      | Couchbase .NET SDK         |

Detect SDK methods, query literals, transaction usage, durability settings, subdocument operations and application-generated queries.

Dynamic queries that cannot be resolved statically must be reported as unknown rather than compatible.

### **21.3 Workload qualification**

Calculate separate metrics for:

- Observed operation volume.
- Unique operation signatures.
- Unique SQL++ query fingerprints.
- Business-critical application paths.
- Required consistency guarantees.
- Required durability guarantees.
- Peak throughput and tail latency.
- Unsupported features.
- Unknown or unobserved dependencies.

### **21.4 Assessment output**

### **Migration readiness report**

Example

Data volume

# **420 GB**

Documents

# **84.2M**

Observed operation coverage

# **98.4%**

Unique query coverage

# **91.2%**

KV operations

100%

Subdocuments

98%

SQL++

91.2%

Indexes

94%

SDK transactions

0%

**Migration status**

Blocked

Unsupported transaction paths require remediation before production cutover.

Illustrative data, not an actual customer assessment.

A workload with 99.99% compatible operations can still be unsuitable for migration if the remaining operations control payments, inventory or other critical state.

### **21.5 Assessor report schema**

```
{
  "assessment_version": "1.0",
  "source_version": "7.6.x",
  "workload": {
    "document_count": 0,
    "data_bytes": 0,
    "peak_operations_per_second": 0
  },
  "compatibility": {
    "operation_coverage": 0,
    "query_coverage": 0,
    "critical_path_coverage": 0,
    "unsupported_features": [],
    "unknown_features": []
  },
  "sizing": {
    "gateway_instances": 0,
    "postgres_cpu": 0,
    "postgres_memory_gb": 0,
    "postgres_storage_gb": 0
  },
  "economics": {
    "existing_annual_tco": 0,
    "projected_annual_tco": 0,
    "migration_cost": 0
  },
  "readiness": "blocked"
}
```

## **22. Migration engine**

### **22.1 Migration modes**

| Mode    | Description                                  | Priority |
| ------- | -------------------------------------------- | -------- |
| Offline | Quiesce, export, import, verify              | P0       |
| Online  | Initial copy and continuous replication      | P1       |
| Shadow  | Replay and compare workload responses        | P1       |
| Canary  | Controlled application migration             | P1       |
| Reverse | Replicate supported target changes to source | P2       |

### **22.2 Migration workflow**

### **22.3 DCP consumer**

Implement:

- Stream establishment.
- Per-vBucket checkpoints.
- Snapshot markers.
- Mutation events.
- Deletion events.
- Expiration events.
- Collection events.
- Failover logs.
- Rollback requests.
- Stream resumption.
- Duplicate-event handling.
- Flow control.

A checkpoint must commit atomically with the mutations it represents.

```
CREATE TABLE cc_migration.checkpoints (
    migration_id UUID NOT NULL,
    bucket_id BIGINT NOT NULL,
    vbucket SMALLINT NOT NULL,
    source_vbucket_uuid NUMERIC(20,0) NOT NULL,
    sequence_number NUMERIC(20,0) NOT NULL,
    snapshot_start NUMERIC(20,0),
    snapshot_end NUMERIC(20,0),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    PRIMARY KEY (
        migration_id,
        bucket_id,
        vbucket
    )
);
```

### **22.4 Verification**

Verify:

- Namespace inventory.
- Document counts at consistent checkpoints.
- Document payload hashes.
- Binary document fidelity.
- Expiration values.
- Required extended attributes.
- Index definitions.
- Query results.
- Permissions.
- Replication lag.
- Application workload replay.

Use partitioned cryptographic checksums to avoid loading entire datasets into memory.

### **22.5 Rollback contract**

Before CouchCorner accepts production writes, the source remains the rollback authority.

After CouchCorner accepts writes, rollback requires verified reverse replication or a controlled export and reconciliation.

The initial release must not claim instant post-cutover rollback.

# **Part III: Compatibility-driven engineering**

## **23. Conformance system**

**The conformance system must exist before the first production feature is implemented.**

CouchCorner development shall be driven by failing compatibility tests.

The conformance repository is independently executable and must be capable of testing any server exposing the relevant Couchbase interfaces.

### **23.1 Test architecture**

### **23.2 Test classifications**

Every test must be classified as one of:

| Status            | Meaning                                           |
| ----------------- | ------------------------------------------------- |
| PASS              | Required behaviour demonstrated                   |
| FAIL              | Behaviour differs from requirement                |
| UNSUPPORTED       | Feature explicitly outside current implementation |
| NOT_APPLICABLE    | Test concerns excluded internal architecture      |
| BLOCKED           | Missing dependency or environment                 |
| NOT_RUN           | Test has not been executed                        |
| REFERENCE_FAILURE | Reference server failed baseline validation       |
| FLAKY             | Result is not reproducible                        |

A failed test must never be silently converted into an unsupported or inapplicable test.

Classification changes require review and documented justification.

## **24. Open-source test inventory**

The following repositories constitute the proposed upstream test acquisition programme.

Repository-level licences are preliminary indicators. Every selected commit, imported test file, fixture and dependency requires verification.

### **24.1 Official Couchbase ecosystem**

| Repository                                                                                                       | Coverage                       | Licence position                             | Priority   |
| ---------------------------------------------------------------------------------------------------------------- | ------------------------------ | -------------------------------------------- | ---------- |
| [couchbase/testrunner](https://github.com/couchbase/testrunner?utm_source=chatgpt.com)                           | Server regression              | Apache 2.0 text present; file audit required | P0         |
| [couchbase/couchbase-python-client](https://github.com/couchbase/couchbase-python-client?utm_source=chatgpt.com) | Python SDK                     | Apache 2.0                                   | P0         |
| [couchbase/couchbase-jvm-clients](https://github.com/couchbase/couchbase-jvm-clients?utm_source=chatgpt.com)     | Java SDK and protocol          | Apache 2.0                                   | P0         |
| [couchbase/couchnode](https://github.com/couchbase/couchnode?utm_source=chatgpt.com)                             | Node.js SDK                    | Apache 2.0                                   | P0         |
| [couchbase/gocb](https://github.com/couchbase/gocb?utm_source=chatgpt.com)                                       | Go SDK                         | Apache 2.0                                   | P0         |
| [couchbase/gocbcore](https://github.com/couchbase/gocbcore?utm_source=chatgpt.com)                               | Binary protocol, topology, DCP | Apache 2.0 in published versions             | P0         |
| [couchbase/gomemcached](https://github.com/couchbase/gomemcached?utm_source=chatgpt.com)                         | Binary protocol codec          | MIT in published versions                    | P0         |
| [couchbase/query](https://github.com/couchbase/query?utm_source=chatgpt.com)                                     | SQL++ semantics                | Mixed, including BSL                         | Restricted |
| [couchbase/couchbase-net-client](https://github.com/couchbase/couchbase-net-client?utm_source=chatgpt.com)       | .NET SDK                       | Verify selected release                      | P1         |
| [couchbase/goxdcr](https://github.com/couchbase/goxdcr?utm_source=chatgpt.com)                                   | Replication                    | Verify selected release and files            | P2         |

**Important:** The Couchbase Query repository uses mixed licensing. It must not be imported wholesale into a competing database product.

Only explicitly cleared files may enter the corpus. Otherwise, independently author tests from publicly documented behaviour and lawful reference-server observations.

### **24.2 General database testing tools**

| Repository                                                                                           | Licence               | Application                   |
| ---------------------------------------------------------------------------------------------------- | --------------------- | ----------------------------- |
| [SQLancer](https://github.com/sqlancer/sqlancer?utm_source=chatgpt.com)                              | MIT                   | Query correctness methodology |
| [YCSB](https://github.com/brianfrankcooper/YCSB?utm_source=chatgpt.com)                              | Apache 2.0            | KV performance                |
| [Jepsen](https://github.com/jepsen-io/jepsen?utm_source=chatgpt.com)                                 | Verify pinned release | Distributed consistency       |
| [Jepsen PostgreSQL](https://github.com/jepsen-io/postgres?utm_source=chatgpt.com)                    | Verify separately     | Isolation testing             |
| [Toxiproxy](https://github.com/Shopify/toxiproxy?utm_source=chatgpt.com)                             | MIT                   | Network fault injection       |
| [pgTAP](https://github.com/theory/pgtap?utm_source=chatgpt.com)                                      | PostgreSQL            | Storage invariants            |
| [PostgreSQL tests](https://github.com/postgres/postgres/tree/master/src/test?utm_source=chatgpt.com) | PostgreSQL            | Backend qualification         |
| [JSONTestSuite](https://github.com/nst/JSONTestSuite?utm_source=chatgpt.com)                         | MIT                   | JSON edge cases               |
| [StreamData](https://github.com/whatyouhide/stream_data?utm_source=chatgpt.com)                      | Apache 2.0            | Property-based testing        |
| [PropEr](https://github.com/proper-testing/proper?utm_source=chatgpt.com)                            | GPL family            | Stateful testing              |
| [go-fuzz](https://github.com/dvyukov/go-fuzz?utm_source=chatgpt.com)                                 | Apache 2.0            | Protocol fuzzing              |
| [k6](https://github.com/grafana/k6?utm_source=chatgpt.com)                                           | AGPL 3.0              | HTTP load testing             |

SQLancer, Jepsen and PostgreSQL's tests are not ready-made Couchbase compatibility suites. Their techniques or workload adapters must be adapted to CouchCorner's external interfaces.

### **24.3 Security testing tools**

| Repository                                                                                   | Licence                 | Application                    |
| -------------------------------------------------------------------------------------------- | ----------------------- | ------------------------------ |
| [OWASP ZAP](https://github.com/zaproxy/zaproxy?utm_source=chatgpt.com)                       | Apache 2.0              | Management and query HTTP APIs |
| [OWASP WSTG](https://github.com/OWASP/wstg?utm_source=chatgpt.com)                           | CC BY-SA 4.0            | Security methodology           |
| [testssl.sh](https://github.com/testssl/testssl.sh?utm_source=chatgpt.com)                   | GPL 2.0                 | TLS validation                 |
| [ScanCode Toolkit](https://github.com/aboutcode-org/scancode-toolkit?utm_source=chatgpt.com) | Verify selected release | Licence auditing               |
| [REUSE](https://github.com/fsfe/reuse-tool?utm_source=chatgpt.com)                           | Verify selected release | Licence provenance enforcement |

Copyleft tools may be used as isolated development infrastructure subject to applicable licence obligations.

### **24.4 Application integration suites**

| Repository                                                                                                 | Coverage                               | Priority |
| ---------------------------------------------------------------------------------------------------------- | -------------------------------------- | -------- |
| [Spring Data Couchbase](https://github.com/spring-projects/spring-data-couchbase?utm_source=chatgpt.com)   | Enterprise Java persistence            | P1       |
| [Ottoman](https://github.com/couchbaselabs/node-ottoman?utm_source=chatgpt.com)                            | Node.js ODM                            | P1       |
| [Kafka Connect Couchbase](https://github.com/couchbase/kafka-connect-couchbase?utm_source=chatgpt.com)     | Streaming integration                  | P2       |
| [Couchbase Spark Connector](https://github.com/couchbase/couchbase-spark-connector?utm_source=chatgpt.com) | Bulk queries and analytics integration | P2       |
| [Couchbase Examples](https://github.com/couchbase-examples?utm_source=chatgpt.com)                         | Representative applications            | P1       |

Exact licences, branches and dependencies must be verified before adoption.

## **25. Test source provenance**

Maintain `sources.lock.yaml`.

```
schema_version: 1

sources:
  - id: couchbase-python-sdk
    repository: https://github.com/couchbase/couchbase-python-client
    commit: PIN_REQUIRED
    expected_license: Apache-2.0
    status: pending_audit

  - id: couchbase-java-sdk
    repository: https://github.com/couchbase/couchbase-jvm-clients
    commit: PIN_REQUIRED
    expected_license: Apache-2.0
    status: pending_audit

  - id: couchbase-testrunner
    repository: https://github.com/couchbase/testrunner
    commit: PIN_REQUIRED
    expected_license: FILE_LEVEL_REVIEW
    status: pending_audit

  - id: couchbase-query
    repository: https://github.com/couchbase/query
    commit: PIN_REQUIRED
    expected_license: MIXED
    status: restricted_import

  - id: sqlancer
    repository: https://github.com/sqlancer/sqlancer
    commit: PIN_REQUIRED
    expected_license: MIT
    status: pending_audit
```

### **25.1 Import policy**

Every imported test must record:

- Source repository.
- Exact commit hash.
- Original file path.
- Original copyright notice.
- SPDX licence identifier.
- Modifications.
- Applicable dependencies.
- Import approval status.
- Fixture provenance.

Unknown or restricted licensing blocks import.

### **25.2 Independent implementation policy**

CouchCorner must not copy proprietary or restricted Couchbase implementation code.

Separate:

- Public protocol specifications.
- Permissively licensed test cases.
- Independently authored tests.
- Reference-server observations.
- Restricted implementation material.

Reference-server licence terms, interoperability rights and trademark use require legal review before commercial distribution.

## **26. Component-to-test mapping**

Every CouchCorner component must have explicit test ownership.

| Component        | Upstream source                 | Independent validation             |
| ---------------- | ------------------------------- | ---------------------------------- |
| `cc_protocol`    | gocbcore, gomemcached, JVM core | StreamData, malformed-frame tests  |
| `cc_topology`    | gocbcore, TestRunner            | Reconnect and failover tests       |
| `cc_auth`        | SDKs, TestRunner                | ZAP, TLS, RBAC isolation           |
| `cc_kv`          | SDKs, TestRunner                | CAS and state-machine testing      |
| `cc_sqlpp`       | Cleared Query tests, SDK tests  | SQLancer-inspired generators       |
| `cc_storage`     | PostgreSQL tests, pgTAP         | Storage invariants                 |
| `cc_index`       | TestRunner, cleared Query tests | Plan and result equivalence        |
| `cc_consistency` | SDK durability tests            | Jepsen histories                   |
| `cc_replication` | gocbcore DCP tests              | Rollback and replay testing        |
| `cc_migration`   | TestRunner generators           | Checksums and interruption tests   |
| `cc_assessor`    | SDK and query corpus            | Synthetic application repositories |
| `cc_management`  | TestRunner REST tests           | API contracts and load testing     |
| `cc_telemetry`   | OpenTelemetry test utilities    | Metric reconciliation              |
| `cc_cli`         | Independent                     | Command contracts and exit codes   |
| `cc_web`         | Phoenix tests                   | Browser and security testing       |

Upstream unit tests that exercise Couchbase-specific internals should be classified as inapplicable to black-box conformance, unless their externally observable behaviour can be independently tested.

## **27. Compatibility corpus structure**

```
couchcorner-conformance/
├── upstream/
│   ├── python-sdk/
│   ├── java-sdk/
│   ├── node-sdk/
│   ├── go-sdk/
│   ├── testrunner/
│   ├── gocbcore/
│   └── gomemcached/
├── suites/
│   ├── protocol/
│   ├── bootstrap/
│   ├── topology/
│   ├── authentication/
│   ├── authorization/
│   ├── kv/
│   ├── cas/
│   ├── counters/
│   ├── expiration/
│   ├── subdocument/
│   ├── collections/
│   ├── sqlpp/
│   ├── indexes/
│   ├── transactions/
│   ├── durability/
│   ├── dcp/
│   ├── migration/
│   ├── management/
│   └── security/
├── generators/
│   ├── documents/
│   ├── protocol/
│   ├── sqlpp/
│   └── operation_sequences/
├── adapters/
│   ├── python/
│   ├── java/
│   ├── node/
│   └── go/
├── oracle/
│   ├── comparator/
│   ├── normalization/
│   └── invariants/
├── chaos/
├── benchmarks/
├── fixtures/
├── reports/
└── licenses/
```

The original upstream tests must remain separate from adapted and independently authored tests.

## **28. Target test corpus**

The initial long-term engineering budget is 25,000 deterministic compatibility cases, supplemented by generated tests.

# **25,000 test cases**

Proposed corpus allocation, not an existing test inventory

SQL++ semantics

8,000

KV operations

2,000

Subdocuments

2,000

Index compatibility

2,000

Binary protocol

1,500

Transactions

1,500

SDK integration

1,500

Authentication and RBAC

1,000

CAS and concurrency

1,000

Collections and topology

1,000

DCP and replication

1,000

Migration

750

Expiration

750

Durability and consistency

500

Management API

500

Additional generated testing targets:

| Test type                    | Proposed volume            |
| ---------------------------- | -------------------------- |
| Protocol fuzzing             | 1 million generated frames |
| JSON document generation     | 100,000 documents          |
| SQL++ generated queries      | 100,000 queries            |
| Stateful operation sequences | 10,000 sequences           |
| Concurrency histories        | 1,000 histories            |
| Failure-injection scenarios  | 100 scenarios              |

These volumes are engineering budgets. Feature and invariant coverage take precedence over raw test counts.

## **29. Canonical test format**

Define a portable YAML format for independently authored compatibility cases.

```
id: CC-KV-CAS-0001
component: cc_kv
feature: compare_and_swap
priority: P0

provenance:
  type: independently_authored
  license: Apache-2.0

requirements:
  compatibility_level: C2
  reference_version: "7.6"

setup:
  bucket: test
  scope: _default
  collection: _default

steps:
  - operation: upsert
    key: customer-1
    value:
      balance: 100
    capture:
      cas: initial_cas

  - operation: replace
    key: customer-1
    cas: "${initial_cas}"
    value:
      balance: 200

  - operation: replace
    key: customer-1
    cas: "${initial_cas}"
    value:
      balance: 300
    expect_error: CAS_MISMATCH

  - operation: get
    key: customer-1
    expect:
      balance: 200

invariants:
  - failed_mutation_does_not_change_document
  - successful_mutation_changes_cas
```

The runner must execute the same operation sequence against both reference and target servers.

## **30. Differential comparator**

### **30.1 Compare exactly**

- Document contents.
- Binary payloads.
- Return types.
- Error categories.
- Explicit query ordering.
- Missing-field behaviour.
- Mutation effects.
- Authorization outcomes.
- Atomicity.
- Required visibility guarantees.

### **30.2 Normalise carefully**

- CAS token values, while preserving equality relationships.
- Request identifiers.
- Generated timestamps within declared tolerances.
- Execution timing.
- Unordered query results.
- Server-specific diagnostic fields.

Unordered query results must be compared as multisets, preserving duplicates.

### **30.3 Never normalise away**

- Incorrect numeric values.
- Missing documents.
- Additional documents.
- Lost updates.
- Incorrect error categories.
- Incorrect explicit ordering.
- Unauthorized data access.
- Durability violations.
- Partial mutations.

### **30.4 Reproduction artifacts**

Every failing generated test must preserve:

```
{
  "test_id": "CC-SQLPP-00142",
  "seed": 123456,
  "reference_version": "PINNED",
  "target_commit": "PINNED",
  "sdk_version": "PINNED",
  "setup": {},
  "operations": [],
  "expected": {},
  "actual": {},
  "classification": "FAIL"
}
```

A failing randomised test becomes a deterministic regression case after minimisation.

## **31. SQL++ correctness testing**

### **31.1 Semantic test domains**

| Domain              | Coverage                            |
| ------------------- | ----------------------------------- |
| Scalar values       | Numbers, strings, booleans          |
| Special values      | NULL, MISSING                       |
| Comparisons         | Equality, ordering, mixed types     |
| Arithmetic          | Precision, overflow, invalid inputs |
| Arrays              | ANY, EVERY, indexing, slicing       |
| Objects             | Nested access, escaped keys         |
| Projection          | RAW, VALUE, aliases, missing fields |
| Aggregation         | Empty sets, grouping, DISTINCT      |
| Joins               | Inner, outer, nested                |
| Subqueries          | Correlated and uncorrelated         |
| Mutations           | INSERT, UPDATE, UPSERT, DELETE      |
| Metadata            | Document IDs, CAS                   |
| Parameters          | Named and positional                |
| Prepared statements | Cache and invalidation              |
| Indexes             | Result equivalence                  |
| Errors              | Syntax, namespace, type errors      |

### **31.2 Metamorphic testing**

Adapt SQLancer's methodology to generate equivalent SQL++ queries.

For example:

```
SELECT RAW META(c).id
FROM customers AS c
WHERE c.age >= 30;
```

Compare with:

```
SELECT RAW META(c).id
FROM customers AS c
WHERE c.age = 30

UNION ALL

SELECT RAW META(c).id
FROM customers AS c
WHERE c.age > 30;
```

The equivalence generator must establish valid preconditions under SQL++ semantics.

### **31.3 Query partitioning**

Generate predicates and partition data according to:

- Predicate true.
- Predicate false.
- Predicate null.
- Predicate missing.

Compare recombined results with the original query when the transformation is semantically valid.

### **31.4 Index invariance**

For supported queries:

1. Execute without the candidate secondary index.
2. Create the index.
3. Execute again.
4. Compare results.
5. Mutate representative documents.
6. Repeat the comparison.
7. Drop the index.
8. Verify results again.

Performance improvements must not change query meaning.

## **32. Elixir property testing**

Use StreamData for protocol, document and operation generation.

```
defmodule CouchCorner.Protocol.PropertyTest do
  use ExUnit.Case
  use ExUnitProperties

  property "valid frames preserve request fields" do
    check all opaque <- integer(0..4_294_967_295),
              key <- binary(min_length: 1, max_length: 250),
              value <- binary(max_length: 4096) do

      frame = %{
        opcode: :set,
        opaque: opaque,
        key: key,
        value: value
      }

      encoded = Protocol.encode(frame)

      assert {:ok, decoded, <<>>} =
               Protocol.decode(encoded)

      assert decoded.opaque == opaque
      assert decoded.key == key
      assert decoded.value == value
    end
  end
end
```

This example assumes a proposed codec interface. The production tests must match the actual interface and independently generated wire fixtures.

### **32.1 Required properties**

| Component     | Property                                            |
| ------------- | --------------------------------------------------- |
| Protocol      | Encode/decode preserves valid fields                |
| Protocol      | Arbitrary fragmentation preserves meaning           |
| Protocol      | Invalid frames remain isolated                      |
| KV            | Failed mutations preserve document state            |
| CAS           | Stale CAS cannot overwrite newer state              |
| Expiration    | Expired records remain invisible                    |
| Counters      | Concurrent operations preserve atomicity            |
| Subdocuments  | Failed multi-path mutation rolls back               |
| SQL++         | Equivalent expressions preserve results             |
| Authorization | Namespace isolation is maintained                   |
| Migration     | Repeated event application is idempotent            |
| Storage       | Raw and queryable representations remain consistent |

## **33. Stateful concurrency testing**

Use a reference model and generated operation sequences.

Each test sequence may include:

- Insert.
- Upsert.
- Get.
- Replace.
- Remove.
- CAS mutation.
- Increment.
- Decrement.
- Touch.
- Expiration.
- Concurrent subdocument mutations.

Validate final state and operation histories.

### **33.1 Jepsen integration**

Develop a Couchbase SDK-backed Jepsen client.

Test:

| Model                 | Required validation                |
| --------------------- | ---------------------------------- |
| Single-key register   | Linearizability where guaranteed   |
| CAS register          | Conditional mutation correctness   |
| Counter               | Atomic updates                     |
| Multi-key transaction | Certified isolation guarantees     |
| Set                   | Lost-update detection              |
| Append history        | Acknowledged mutation preservation |

The checker must use the advertised consistency model. Do not require guarantees that the supported Couchbase profile itself does not provide.

### **33.2 Fault injection**

Toxiproxy provides TCP-level faults. Linux netem provides packet-level impairment.

Mandatory scenarios:

| Failure                       | Required invariant                 |
| ----------------------------- | ---------------------------------- |
| Gateway crash during mutation | No partial mutation                |
| Disconnect after commit       | Correct ambiguous outcome          |
| PostgreSQL primary failure    | Certified durability maintained    |
| Concurrent inserts            | Uniqueness maintained              |
| CAS contention                | No stale overwrite                 |
| Expiration worker failure     | Expired records invisible          |
| Disk exhaustion               | No false acknowledgement           |
| DCP interruption              | Correct checkpoint recovery        |
| DCP rollback                  | Valid source history restored      |
| Reconnect storm               | Bounded resource consumption       |
| Query cancellation            | Resources released                 |
| Migration interruption        | Safe resumption                    |
| Certificate rotation          | Supported clients reconnect safely |

## **34. Compatibility reporting**

Every release must publish an independently reproducible report.

### **CouchCorner Conformance**

Mock report

Illustrative results only

Passed

# **22,800**

Total cases

# **25,000**

Failed

# **200**

Unsupported

# **2,000**

Protocol

100%

Python SDK

100%

Java SDK

98%

Node.js SDK

99%

KV

100%

SQL++

93%

Transactions

65%

DCP

82%

**Release qualification**

Blocked

Report two separate measures:

\\[ \text{Overall coverage} = \frac{\text{Passed applicable tests}} {\text{All applicable tests}} \\]

\\[ \text{Supported-feature pass rate} = \frac{\text{Passed supported tests}} {\text{All supported tests}} \\]

A release may have incomplete overall coverage, but it must not have unresolved failures within its certified feature profile.

### **34.1 Reporting artifacts**

```
reports/
└── release-1.0.0/
    ├── manifest.json
    ├── compatibility.json
    ├── junit.xml
    ├── coverage.csv
    ├── unsupported.json
    ├── failures/
    ├── benchmarks.json
    ├── environment.json
    ├── licenses.json
    └── index.html
```

# **Part IV: Performance and production readiness**

## **35. Performance specification**

### **35.1 Reference environment**

| Component             | Configuration              |
| --------------------- | -------------------------- |
| Gateway               | 8 vCPU, 16 GB RAM          |
| PostgreSQL            | 16 vCPU, 64 GB RAM         |
| Storage               | NVMe SSD                   |
| Network               | Same availability zone     |
| Dataset               | 10 million documents       |
| Average document size | 1 KB                       |
| Client connections    | 1,000                      |
| Durability            | Explicit benchmark profile |

Benchmark Couchbase on an appropriately configured reference deployment and report total resource consumption.

### **35.2 Initial acceptance targets**

| Metric                 | Target         |
| ---------------------- | -------------- |
| KV read p50            | ≤ 2 ms         |
| KV read p99            | ≤ 10 ms        |
| KV write p99           | ≤ 20 ms        |
| Point reads            | 20,000 ops/sec |
| Point writes           | 5,000 ops/sec  |
| Mixed workload         | 10,000 ops/sec |
| Gateway overhead p50   | ≤ 500 µs       |
| Concurrent connections | 10,000         |
| Soak duration          | 72 hours       |

These are provisional targets. Throughput and latency must be reported together at a declared concurrency and durability level.

### **35.3 YCSB workloads**

### **Required benchmark workloads**

Read

Write/update

Scan

A · Update heavy

50%

50%

B · Read mostly

95%

C · Read only

100%

D · Read latest

95%

E · Short scans

95%

F · Read-modify-write

50%

50%

Workload F uses compound read-modify-write operations.

### **35.4 Additional workload profiles**

| Profile                  | Purpose                        |
| ------------------------ | ------------------------------ |
| Uniform key distribution | Baseline                       |
| Zipfian distribution     | Realistic popularity skew      |
| Hot-key contention       | PostgreSQL lock behaviour      |
| Dataset larger than RAM  | Storage performance            |
| Large documents          | TOAST and network overhead     |
| TTL-heavy                | Expiration and vacuum pressure |
| Write-heavy              | WAL amplification              |
| SQL++ mixed with KV      | Resource isolation             |
| Bulk migration           | Sustained ingestion            |
| Reconnect storm          | Gateway resilience             |
| Failover under load      | Recovery behaviour             |

### **35.5 Economic benchmark**

Measure:

- Operations per CPU core.
- Operations per GB RAM.
- Operations per dollar.
- Storage amplification.
- WAL bytes per mutation.
- Network bytes per operation.
- PostgreSQL vacuum overhead.
- Gateway CPU overhead.
- Query compilation overhead.
- Tail latency under sustained load.

The most commercially important performance metric is cost per successful operation at the customer's required service level.

## **36. Reliability specification**

| Failure scenario           | Required behaviour                 |
| -------------------------- | ---------------------------------- |
| Elixir process crash       | Supervised restart                 |
| Gateway termination        | SDK reconnect                      |
| PostgreSQL connection loss | Bounded retry and compatible error |
| PostgreSQL primary failure | Reconnect following promotion      |
| Long-running query         | Cancellation                       |
| Expiration worker failure  | Logical expiry maintained          |
| Migration interruption     | Resume from durable checkpoint     |
| Memory pressure            | Controlled rejection               |
| Network congestion         | Backpressure                       |
| Disk exhaustion            | No false write acknowledgement     |
| Catalog cache invalidation | Correct metadata refresh           |

### **36.1 High availability**

Production topology:

- At least two CouchCorner gateways.
- PostgreSQL primary and appropriately configured standby infrastructure.
- Existing PostgreSQL failover management.
- Private database connectivity.
- Automated backups.
- Tested recovery procedures.

CouchCorner shall not implement a PostgreSQL consensus or election system.

### **36.2 Recovery targets**

| Metric                  | Proposed target                                   |
| ----------------------- | ------------------------------------------------- |
| Gateway recovery        | Under 30 seconds                                  |
| PostgreSQL failover     | Under 60 seconds, deployment-dependent            |
| RPO                     | Zero for certified synchronous durability profile |
| Backup recovery         | Customer-specific                                 |
| Production availability | 99.95%                                            |

These targets require qualification against the actual deployment architecture.

## **37. Security specification**

| Control                  | Requirement                               |
| ------------------------ | ----------------------------------------- |
| TLS                      | Mandatory by default                      |
| Authentication           | Compatible SASL mechanisms                |
| RBAC                     | Namespace-aware                           |
| Query authorization      | Every resolved namespace                  |
| SQL injection prevention | Parameterisation                          |
| Credential storage       | Strong verifiers                          |
| Audit logging            | Authentication and administrative changes |
| Encryption at rest       | PostgreSQL deployment controls            |
| Secrets                  | External injection or protected files     |
| Rate limiting            | Per-user and global                       |
| Resource abuse           | Bounded requests                          |
| Dependency security      | Automated scanning                        |
| Supply chain             | SBOM and signed releases                  |
| Migration data           | Local processing by default               |

### **37.1 Mandatory security tests**

- Authentication bypass.
- Cross-collection access.
- SQL injection through SQL++ expressions.
- SQL injection through namespace identifiers.
- Prepared statement privilege escalation.
- Malformed binary frames.
- Oversized frames.
- Compression bombs.
- Credential leakage.
- Query error information leakage.
- Connection exhaustion.
- Query resource exhaustion.
- Administrative endpoint access.
- TLS downgrade attempts.

No unresolved critical security vulnerability is acceptable for a production release.

## **38. Observability**

### **38.1 Metrics**

| Category      | Metrics                                  |
| ------------- | ---------------------------------------- |
| KV            | Throughput, latency, status codes        |
| Query         | Parse, compile, execute, encode          |
| PostgreSQL    | Connections, locks, WAL, vacuum          |
| BEAM          | Memory, schedulers, reductions           |
| Network       | Connections, bytes, reconnects           |
| Topology      | Configuration revisions                  |
| Indexes       | Size, usage, build progress              |
| Expiration    | Backlog and cleanup throughput           |
| Migration     | Lag, checkpoints, verification           |
| Security      | Failed authentication, denied operations |
| Compatibility | Unsupported operations                   |

### **38.2 Required latency decomposition**

### **Example query latency breakdown**

# **8.4 ms**

Synthetic example

Parsing

0.2 ms

Compilation

0.4 ms

Connection acquisition

1.1 ms

PostgreSQL execution

6.2 ms

Response encoding

0.5 ms

Query fingerprints and correlation IDs must connect gateway traces to PostgreSQL execution.

Sensitive query literals are redacted by default.

# **Part V: Deployment and development**

## **39. Configuration**

Use environment variables and a validated configuration file.

```
server:
  node_name: couchcorner-1
  advertised_host: localhost

  kv:
    port: 11207
    tls: true
    max_connections: 10000
    max_inflight_per_connection: 128
    max_frame_bytes: 33554432

  query:
    port: 18093
    tls: true
    max_concurrent_queries: 64
    default_timeout_ms: 75000

  management:
    port: 18091
    tls: true

postgres:
  url_env: DATABASE_URL

  pools:
    kv: 32
    query: 16
    admin: 4
    migration: 8

storage:
  initial_partitions: 16
  document_representation: raw_and_jsonb

maintenance:
  expiration:
    enabled: true
    batch_size: 1000
    interval_ms: 5000

compatibility:
  reference_profile: couchbase-7.6
  unsupported_operation_policy: reject

telemetry:
  prometheus:
    enabled: true
    port: 9090
```

Configuration values are proposed defaults and must be validated against certified protocol limits.

Unknown configuration fields must generate explicit errors.

## **40. Deployment**

### **40.1 Development**

Provide a Docker Compose environment containing:

- CouchCorner.
- PostgreSQL.
- Optional reference Couchbase test server.
- Optional conformance runner.
- Optional Toxiproxy.

The production runtime requires only CouchCorner and PostgreSQL.

### **40.2 Production**

Support:

| Deployment              | Priority |
| ----------------------- | -------- |
| Linux binary release    | P0       |
| OCI container           | P0       |
| Docker Compose          | P0       |
| Kubernetes              | P1       |
| Helm chart              | P1       |
| Managed PostgreSQL      | P1       |
| CloudNativePG           | P1       |
| Air-gapped installation | P1       |

### **40.3 Operational requirements**

- Graceful shutdown.
- Readiness and liveness endpoints.
- Connection draining.
- Database migration coordination.
- Version compatibility checks.
- Backup documentation.
- Restore documentation.
- Rolling gateway upgrades.
- Explicit storage schema upgrade policy.

Database migrations must use controlled locks to prevent concurrent gateway startup from applying the same migration simultaneously.

## **41. CLI**

Provide a single executable.

```
# Server
couchcorner start
couchcorner status
couchcorner doctor

# Assessment
couchcorner assess \
  --source couchbases://source.example.com \
  --output assessment.json

# Query compilation
couchcorner translate \
  'SELECT * FROM customers LIMIT 10'

# Migration
couchcorner migrate plan
couchcorner migrate start
couchcorner migrate status
couchcorner migrate verify
couchcorner migrate pause
couchcorner migrate resume

# Compatibility
couchcorner compatibility report
couchcorner compatibility test

# Performance
couchcorner benchmark \
  --workload ycsb-a \
  --duration 300

# Diagnostics
couchcorner diagnostics collect
```

Every administrative command must support machine-readable output and documented exit codes.

## **42. CI/CD pipeline**

### **42.1 Test execution tiers**

| Tier | Trigger           | Target duration | Coverage                |
| ---- | ----------------- | --------------- | ----------------------- |
| L0   | Local development | 30 seconds      | Unit tests              |
| L1   | Commit            | 5 minutes       | Protocol, storage, KV   |
| L2   | Pull request      | 30 minutes      | Differential regression |
| L3   | Nightly           | 2 hours         | SDK and SQL++           |
| L4   | Nightly           | 4 hours         | Generated tests         |
| L5   | Weekly            | 12 hours        | Jepsen and migration    |
| L6   | Release candidate | 72 hours        | Soak and qualification  |

These execution budgets require parallelisation as the corpus grows.

### **42.2 Required pipeline stages**

\#chatgpt-mermaid-\_r_47g\_{font-family:-apple-system-body,ui-sans-serif,-apple-system,system-ui,Segoe UI,Helvetica,Apple Color Emoji,Arial,sans-serif,Segoe UI Emoji,Segoe UI Symbol;font-size:16px;fill:rgb(13, 13, 13);}@keyframes edge-animation-frame{from{stroke-dashoffset:0;}}@keyframes dash{to{stroke-dashoffset:0;}}#chatgpt-mermaid-\_r_47g\_ .edge-animation-slow{stroke-dasharray:9,5!important;stroke-dashoffset:900;animation:dash 50s linear infinite;stroke-linecap:round;}#chatgpt-mermaid-\_r_47g\_ .edge-animation-fast{stroke-dasharray:9,5!important;stroke-dashoffset:900;animation:dash 20s linear infinite;stroke-linecap:round;}#chatgpt-mermaid-\_r_47g\_ .error-icon{fill:rgb(243, 243, 243);}#chatgpt-mermaid-\_r_47g\_ .error-text{fill:rgb(13, 13, 13);stroke:rgb(13, 13, 13);}#chatgpt-mermaid-\_r_47g\_ .edge-thickness-normal{stroke-width:1px;}#chatgpt-mermaid-\_r_47g\_ .edge-thickness-thick{stroke-width:3.5px;}#chatgpt-mermaid-\_r_47g\_ .edge-pattern-solid{stroke-dasharray:0;}#chatgpt-mermaid-\_r_47g\_ .edge-thickness-invisible{stroke-width:0;fill:none;}#chatgpt-mermaid-\_r_47g\_ .edge-pattern-dashed{stroke-dasharray:3;}#chatgpt-mermaid-\_r_47g\_ .edge-pattern-dotted{stroke-dasharray:2;}#chatgpt-mermaid-\_r_47g\_ .marker{fill:rgb(143, 143, 143);stroke:rgb(143, 143, 143);}#chatgpt-mermaid-\_r_47g\_ .marker.cross{stroke:rgb(143, 143, 143);}#chatgpt-mermaid-\_r_47g\_ svg{font-family:-apple-system-body,ui-sans-serif,-apple-system,system-ui,Segoe UI,Helvetica,Apple Color Emoji,Arial,sans-serif,Segoe UI Emoji,Segoe UI Symbol;font-size:16px;}#chatgpt-mermaid-\_r_47g\_ p{margin:0;}#chatgpt-mermaid-\_r_47g\_ .label{font-family:-apple-system-body,ui-sans-serif,-apple-system,system-ui,Segoe UI,Helvetica,Apple Color Emoji,Arial,sans-serif,Segoe UI Emoji,Segoe UI Symbol;color:rgb(13, 13, 13);}#chatgpt-mermaid-\_r_47g\_ .cluster-label text{fill:rgb(13, 13, 13);}#chatgpt-mermaid-\_r_47g\_ .cluster-label span{color:rgb(13, 13, 13);}#chatgpt-mermaid-\_r_47g\_ .cluster-label span p{background-color:transparent;}#chatgpt-mermaid-\_r_47g\_ .label text,#chatgpt-mermaid-\_r_47g\_ span{fill:rgb(13, 13, 13);color:rgb(13, 13, 13);}#chatgpt-mermaid-\_r_47g\_ .node rect,#chatgpt-mermaid-\_r_47g\_ .node circle,#chatgpt-mermaid-\_r_47g\_ .node ellipse,#chatgpt-mermaid-\_r_47g\_ .node polygon,#chatgpt-mermaid-\_r_47g\_ .node path{fill:rgb(222, 234, 251);stroke:rgb(83, 154, 248);stroke-width:1px;}#chatgpt-mermaid-\_r_47g\_ .rough-node .label text,#chatgpt-mermaid-\_r_47g\_ .node .label text,#chatgpt-mermaid-\_r_47g\_ .image-shape .label,#chatgpt-mermaid-\_r_47g\_ .icon-shape .label{text-anchor:middle;}#chatgpt-mermaid-\_r_47g\_ .node .katex path{fill:#000;stroke:#000;stroke-width:1px;}#chatgpt-mermaid-\_r_47g\_ .rough-node .label,#chatgpt-mermaid-\_r_47g\_ .node .label,#chatgpt-mermaid-\_r_47g\_ .image-shape .label,#chatgpt-mermaid-\_r_47g\_ .icon-shape .label{text-align:center;}#chatgpt-mermaid-\_r_47g\_ .node.clickable{cursor:pointer;}#chatgpt-mermaid-\_r_47g\_ .root .anchor path{fill:rgb(143, 143, 143)!important;stroke-width:0;stroke:rgb(143, 143, 143);}#chatgpt-mermaid-\_r_47g\_ .arrowheadPath{fill:rgb(143, 143, 143);}#chatgpt-mermaid-\_r_47g\_ .edgePath .path{stroke:rgb(143, 143, 143);stroke-width:1px;}#chatgpt-mermaid-\_r_47g\_ .flowchart-link{stroke:rgb(143, 143, 143);fill:none;}#chatgpt-mermaid-\_r_47g\_ .edgeLabel{background-color:rgb(252, 252, 252);text-align:center;}#chatgpt-mermaid-\_r_47g\_ .edgeLabel p{background-color:rgb(252, 252, 252);}#chatgpt-mermaid-\_r_47g\_ .edgeLabel rect{opacity:0.5;background-color:rgb(252, 252, 252);fill:rgb(252, 252, 252);}#chatgpt-mermaid-\_r_47g\_ .labelBkg{background-color:rgba(252, 252, 252, 0.5);}#chatgpt-mermaid-\_r_47g\_ .cluster rect{fill:rgb(243, 243, 243);stroke:rgba(0, 0, 0, 0.1);stroke-width:1px;}#chatgpt-mermaid-\_r_47g\_ .cluster text{fill:rgb(13, 13, 13);}#chatgpt-mermaid-\_r_47g\_ .cluster span{color:rgb(13, 13, 13);}#chatgpt-mermaid-\_r_47g\_ div.mermaidTooltip{position:absolute;text-align:center;max-width:200px;padding:2px;font-family:-apple-system-body,ui-sans-serif,-apple-system,system-ui,Segoe UI,Helvetica,Apple Color Emoji,Arial,sans-serif,Segoe UI Emoji,Segoe UI Symbol;font-size:12px;background:rgb(243, 243, 243);border:1px solid rgba(0, 0, 0, 0.1);border-radius:2px;pointer-events:none;z-index:100;}#chatgpt-mermaid-\_r_47g\_ .flowchartTitleText{text-anchor:middle;font-size:18px;fill:rgb(13, 13, 13);}#chatgpt-mermaid-\_r_47g\_ rect.text{fill:none;stroke-width:0;}#chatgpt-mermaid-\_r_47g\_ .icon-shape,#chatgpt-mermaid-\_r_47g\_ .image-shape{background-color:rgb(252, 252, 252);text-align:center;}#chatgpt-mermaid-\_r_47g\_ .icon-shape p,#chatgpt-mermaid-\_r_47g\_ .image-shape p{background-color:rgb(252, 252, 252);padding:2px;}#chatgpt-mermaid-\_r_47g\_ .icon-shape .label rect,#chatgpt-mermaid-\_r_47g\_ .image-shape .label rect{opacity:0.5;background-color:rgb(252, 252, 252);fill:rgb(252, 252, 252);}#chatgpt-mermaid-\_r_47g\_ .label-icon{display:inline-block;height:1em;overflow:visible;vertical-align:-0.125em;}#chatgpt-mermaid-\_r_47g\_ .node .label-icon path{fill:currentColor;stroke:revert;stroke-width:revert;}#chatgpt-mermaid-\_r_47g\_ .node .neo-node{stroke:rgb(83, 154, 248);}#chatgpt-mermaid-\_r_47g\_ [data-look="neo"].node rect,#chatgpt-mermaid-\_r_47g\_ [data-look="neo"].cluster rect,#chatgpt-mermaid-\_r_47g\_ [data-look="neo"].node polygon{stroke:url(#chatgpt-mermaid-\_r_47g\_-gradient);filter:drop-shadow( 1px 2px 2px rgba(185,185,185,1));}#chatgpt-mermaid-\_r_47g\_ [data-look="neo"].swimlane.cluster rect{filter:none;}#chatgpt-mermaid-\_r_47g\_ [data-look="neo"].node path{stroke:url(#chatgpt-mermaid-\_r_47g\_-gradient);stroke-width:1px;}#chatgpt-mermaid-\_r_47g\_ [data-look="neo"].node .outer-path{filter:drop-shadow( 1px 2px 2px rgba(185,185,185,1));}#chatgpt-mermaid-\_r_47g\_ [data-look="neo"].node .neo-line path{stroke:rgb(83, 154, 248);filter:none;}#chatgpt-mermaid-\_r_47g\_ [data-look="neo"].node circle{stroke:url(#chatgpt-mermaid-\_r_47g\_-gradient);filter:drop-shadow( 1px 2px 2px rgba(185,185,185,1));}#chatgpt-mermaid-\_r_47g\_ [data-look="neo"].node circle .state-start{fill:#000000;}#chatgpt-mermaid-\_r_47g\_ [data-look="neo"].icon-shape .icon{fill:url(#chatgpt-mermaid-\_r_47g\_-gradient);filter:drop-shadow( 1px 2px 2px rgba(185,185,185,1));}#chatgpt-mermaid-\_r_47g\_ [data-look="neo"].icon-shape .icon-neo path{stroke:url(#chatgpt-mermaid-\_r_47g\_-gradient);filter:drop-shadow( 1px 2px 2px rgba(185,185,185,1));}#chatgpt-mermaid-\_r_47g\_ .node text{font-size:14px;font-weight:600;letter-spacing:normal;fill:rgb(0, 79, 153);}#chatgpt-mermaid-\_r_47g\_ .edgeLabels text{font-size:13px;font-weight:600;letter-spacing:-0.08px;fill:rgb(0, 79, 153);}#chatgpt-mermaid-\_r_47g\_ .node tspan[font-weight="normal"],#chatgpt-mermaid-\_r_47g\_ .edgeLabels tspan[font-weight="normal"]{font-weight:600;}#chatgpt-mermaid-\_r_47g\_ .edgeLabel .label rect{opacity:1;rx:13px;ry:13px;fill:rgb(245, 250, 255);stroke:rgb(206, 219, 229);stroke-width:1px;}#chatgpt-mermaid-\_r_47g\_ .node rect,#chatgpt-mermaid-\_r_47g\_ .node circle,#chatgpt-mermaid-\_r_47g\_ .node ellipse,#chatgpt-mermaid-\_r_47g\_ .node polygon,#chatgpt-mermaid-\_r_47g\_ .node path{fill:rgb(229, 243, 255);stroke:rgba(0, 0, 0, 0.1);stroke-width:1px;}#chatgpt-mermaid-\_r_47g\_ .node rect{rx:16px;ry:16px;}#chatgpt-mermaid-\_r_47g\_ .mermaid-decision .label-container{fill:rgb(245, 250, 255);stroke:rgb(206, 219, 229);stroke-dasharray:2,2;}#chatgpt-mermaid-\_r_47g\_ .edgePaths .flowchart-link{stroke:rgb(143, 143, 143);stroke-width:1px;stroke-linecap:round;stroke-linejoin:round;}#chatgpt-mermaid-\_r_47g\_ .marker{fill:rgb(143, 143, 143);stroke:rgb(143, 143, 143);}#chatgpt-mermaid-\_r_47g\_ :root{--mermaid-font-family:-apple-system-body,ui-sans-serif,-apple-system,system-ui,Segoe UI,Helvetica,Apple Color Emoji,Arial,sans-serif,Segoe UI Emoji,Segoe UI Symbol;}Source changeFormatting and static analysisUnit and property testsPostgreSQL integrationReference CouchbasevalidationDifferential compatibilitySecurity and licence scanningPerformance regressionRelease gates passed?Signed release and reportBlock releaseYesNo

### **42.3 Unified conformance interface**

```
make test
make test-protocol
make test-bootstrap
make test-kv
make test-cas
make test-expiration
make test-subdocument
make test-sqlpp
make test-index
make test-sdk
make test-differential
make test-security
make test-migration
make test-chaos
make benchmark
make report
```

Every command must produce structured results.

## **43. Agentic development workflow**

CouchCorner should be designed for multiple coding agents working on independently verifiable engineering tasks.

### **43.1 Agent task contract**

Each task must contain:

```
task_id: CC-KV-001
component: cc_kv
objective: Implement atomic document insertion

allowed_paths:
  - apps/cc_kv/
  - apps/cc_storage/
  - test/

required_tests:
  - CC-KV-INSERT-0001
  - CC-KV-INSERT-0002
  - CC-KV-INSERT-0003

acceptance:
  - reference_behavior_matches
  - no_existing_regressions
  - no_new_runtime_dependencies
  - documented_error_mapping
```

### **43.2 Development rules**

- A failing conformance test precedes feature implementation.
- Agents cannot weaken acceptance tests to make implementations pass.
- Upstream test modifications require explicit review.
- Unsupported-feature classifications require review.
- Every fix includes a regression test.
- Shared protocol and semantic contracts require coordinated changes.
- Agents must not introduce unapproved infrastructure dependencies.
- Generated code must pass the same security and licence checks as human-authored code.

The independent test repository acts as the authority. The implementation repository is not permitted to redefine compatibility.

## **44. Engineering roadmap**

The following is an aggressive 24-week design-partner roadmap for a small experienced team. Broad Couchbase parity will require substantially longer.

### **Implementation roadmap**

Six-month focused workload qualification

M1

M2

M3

M4

M5

M6

Conformance platform

Protocol/bootstrap

KV and storage

Subdocuments

SQL++ compiler

Index compatibility

Assessor

Offline migration

Security and HA

DCP migration

Design partner

### **Phase 0: Conformance infrastructure**

**Weeks 1–2**

Deliver:

- Independent conformance repository.
- Pinned reference Couchbase environment.
- Upstream repository acquisition.
- File-level licence scanning.
- SDK integration baseline.
- Differential comparator.
- Initial protocol fixtures.
- Automated test reports.

Exit condition: the test infrastructure executes reproducible tests against the reference server.

### **Phase 1: Architectural proof**

**Weeks 2–4**

Deliver:

- Elixir umbrella application.
- PostgreSQL catalog.
- Document storage.
- Ranch TCP listener.
- Binary frame decoder.
- Authentication.
- SDK bootstrap.
- GET, INSERT, UPSERT, REMOVE.
- Initial CAS.

Exit condition: an official Python SDK completes CRUD through CouchCorner.

### **Phase 2: KV qualification**

**Weeks 4–10**

Deliver:

- Collections.
- Counters.
- Expiration.
- CAS concurrency.
- Subdocument operations.
- Error mapping.
- Java, Python, Node.js and Go SDK certification.
- YCSB benchmarks.

Exit condition: all supported C2 conformance cases pass.

### **Phase 3: SQL++ qualification**

**Weeks 5–17**

Deliver:

- Lexer and parser.
- AST.
- Semantic type system.
- Missing-value handling.
- Core query compiler.
- Query mutations.
- Index management.
- Prepared statements.
- Query HTTP interface.
- SQL++ generated testing.

Exit condition: all business-critical query patterns from the selected design partner pass.

### **Phase 4: Migration and production qualification**

**Weeks 10–24**

Deliver:

- Assessor.
- Offline migration.
- Verification.
- DCP consumer.
- Observability.
- Security assessment.
- HA qualification.
- Backup and restore.
- Controlled production cutover.

Exit condition: a selected workload operates successfully with measured compatibility and lower TCO.

## **45. Initial engineering backlog**

### **Sprint 0: Build the examination system**

**Sprint 0**

0/12

CC-T001 · Create independent conformance repository

CC-T002 · Pin upstream SDK repositories

CC-T003 · Audit upstream test licences

CC-T004 · Deploy reference Couchbase 7.6

CC-T005 · Execute reference SDK integration suites

CC-T006 · Classify applicable upstream tests

CC-T007 · Implement canonical test format

CC-T008 · Implement differential comparator

CC-T009 · Create protocol fixture corpus

CC-T010 · Configure property-based testing

CC-T011 · Configure YCSB and Toxiproxy

CC-T012 · Publish reference baseline report

**Sprint 1: First working database**

0/18

CC-001 · Create Elixir umbrella project

CC-002 · Create PostgreSQL catalog

CC-003 · Implement document storage

CC-004 · Implement Ranch listener

CC-005 · Implement binary framing

CC-006 · Implement HELLO negotiation

CC-007 · Implement SASL authentication

CC-008 · Implement virtual cluster configuration

CC-009 · Implement bucket selection

CC-010 · Implement collection manifest

CC-011 · Implement GET

CC-012 · Implement UPSERT

CC-013 · Implement INSERT

CC-014 · Implement REMOVE

CC-015 · Implement CAS

CC-016 · Pass Python SDK integration

CC-017 · Pass Java SDK bootstrap

CC-018 · Run first performance benchmark

Total engineering tasks completed

**0/30**

The first architectural milestone is not a management console or a polished website.

It is an official Couchbase SDK writing a document to PostgreSQL through Elixir, with a passing independent compatibility test.

# **Part VI: Commercial specification**

## **46. Target customers**

### **46.1 Ideal customer profile**

| Attribute                             | Target                                      |
| ------------------------------------- | ------------------------------------------- |
| Existing database                     | Couchbase Server                            |
| Annual database TCO                   | USD $100k+                                  |
| Primary workload                      | KV and operational documents                |
| Query workload                        | Moderate SQL++ usage                        |
| Existing PostgreSQL expertise         | Preferred                                   |
| Migration trigger                     | Contract renewal or consolidation           |
| Latency requirement                   | Compatible with measured PostgreSQL profile |
| Mobile synchronization dependency     | None                                        |
| Active-active multi-region dependency | None initially                              |

### **46.2 Priority industries**

| Industry           | Representative workload                   |
| ------------------ | ----------------------------------------- |
| Retail             | Catalogues, customer profiles, inventory  |
| Travel             | Booking metadata, customer sessions       |
| Telecommunications | Subscriber and configuration data         |
| Financial services | Non-critical operational document stores  |
| SaaS               | Tenant metadata and application documents |
| Logistics          | Shipment and tracking metadata            |

Avoid workloads whose primary reason for using Couchbase is an architectural capability CouchCorner cannot economically reproduce.

## **47. Commercial packaging**

| Edition            | Capabilities                                 | Indicative annual price |
| ------------------ | -------------------------------------------- | ----------------------- |
| Community          | KV, core SQL++, CLI                          | Free                    |
| Conformance        | Independent compatibility testing            | Free                    |
| Assessor           | Workload qualification                       | Free                    |
| Professional       | Certified deployment, diagnostics, migration | $12k–$30k               |
| Enterprise         | HA support, SLA, migration assistance        | $50k–$150k              |
| Migration services | Assessment and cutover                       | $25k–$100k/project      |

All prices are USD hypotheses requiring customer validation.

### **47.1 Licensing**

Proposed model:

| Component                        | Licence                                        |
| -------------------------------- | ---------------------------------------------- |
| Core server                      | Apache 2.0                                     |
| Conformance corpus               | Apache 2.0 for independently authored material |
| Imported tests                   | Original applicable licences                   |
| Assessor                         | Apache 2.0                                     |
| Advanced enterprise capabilities | Commercial                                     |
| Support and certification        | Commercial                                     |

Do not relicense imported upstream tests.

CouchCorner must not imply endorsement or official certification by Couchbase.

## **48. Customer TCO model**

The assessor must compare equivalent service levels rather than merely comparing licence fees.

### **CouchCorner economic qualification**

Illustrative costs in USD. Adjust assumptions to match a prospective customer.

**Existing Couchbase deployment**

Licensing

Infrastructure

Operational staffing

**CouchCorner deployment**

PostgreSQL infrastructure

Gateway infrastructure

Subscription

Operational staffing

One-time migration

Couchbase annual TCO

**$276,000**

CouchCorner annual TCO

**$138,000**

Annual savings

# **$138,000**

Cost reduction

# **50.0%**

Migration payback

# **4.3 months**

Three-year net savings

# **$364,000**

Assumes constant annual costs and equivalent capacity, availability and durability. Excludes taxes, financing and workload growth.

The commercial qualification gate should require material savings after including migration costs, gateway infrastructure, PostgreSQL capacity and ongoing support.

## **49. Explicit exclusions**

| Capability                        | Initial decision |
| --------------------------------- | ---------------- |
| Couchbase Mobile                  | Excluded         |
| Sync Gateway                      | Excluded         |
| Eventing Service                  | Deferred         |
| Analytics Service                 | Deferred         |
| Full-text search parity           | Deferred         |
| Vector search parity              | Deferred         |
| XDCR parity                       | Deferred         |
| Native active-active multi-region | Deferred         |
| Memcached buckets                 | Deferred         |
| MapReduce Views                   | Deferred         |
| Distributed PostgreSQL sharding   | Deferred         |
| Other database protocols          | Excluded         |
| Custom storage engine             | Excluded         |
| PostgreSQL fork                   | Prohibited       |

Exclusions must be visible in the assessor and compatibility report.

## **50. Engineering risk register**

| Risk                             | Severity | Mitigation                                      |
| -------------------------------- | -------- | ----------------------------------------------- |
| SDK bootstrap incompatibility    | Critical | Official SDK testing from day one               |
| SQL++ semantic mismatch          | Critical | Differential and generated tests                |
| Silent data corruption           | Critical | State invariants and checksums                  |
| Incorrect durability mapping     | Critical | Explicit certified profiles                     |
| Restricted upstream licensing    | Critical | File-level audit and independent implementation |
| PostgreSQL write amplification   | High     | Early workload benchmarks                       |
| Hot-key contention               | High     | Concurrency testing                             |
| JSONB storage overhead           | High     | Measure physical layouts                        |
| DCP rollback complexity          | High     | Checkpoint and history testing                  |
| SDK transaction incompatibility  | High     | Explicit workload qualification                 |
| Gateway memory pressure          | High     | Bounded queues and binary handling              |
| PostgreSQL connection exhaustion | High     | Separate pools and global budgets               |
| Small addressable market         | High     | Assessor-led customer discovery                 |
| Migration rollback complexity    | High     | Controlled cutover boundaries                   |
| Excessive development scope      | High     | Feature-profile certification                   |

The most important commercial risk is building a technically compatible database that costs more to operate than the system it replaces.

The most important technical risk is returning a successful response with incorrect semantics.

## **51. Production release gates**

### **CouchCorner production qualification**

Not qualified

# **0/16**

**Compatibility**

All certified SDK versions pass bootstrap and integration tests.

**KV correctness**

CRUD, CAS, counters and expiration pass all supported tests.

**SQL++ correctness**

All certified query patterns return equivalent results.

**Subdocuments**

Atomic mutation and path semantics verified.

**Indexes**

Index lifecycle and result equivalence verified.

**Security**

No unresolved critical security defects.

**Concurrency**

No unresolved lost-update or atomicity defects.

**Durability**

Advertised durability profile verified under failures.

**Performance**

Certified workload meets latency and throughput targets.

**Soak**

72-hour sustained workload completed.

**Migration**

Document and metadata verification completed.

**Recovery**

PostgreSQL failover and restoration tested.

**Rollback**

Customer-specific rollback procedure tested.

**Licensing**

All imported material has approved provenance.

**Operations**

Runbooks and diagnostics complete.

**Economics**

Customer-specific TCO demonstrates material savings.

Engineering review checklist. Actual release qualification requires automated evidence and documented approval.

## **52. Definition of done**

A feature is complete only when:

- Its externally observable behaviour is documented.
- Its upstream or independently authored tests have verified provenance.
- The reference Couchbase behaviour has been established.
- The CouchCorner implementation passes differential tests.
- Error handling is verified.
- Concurrency implications are tested.
- Resource consumption is bounded.
- Security implications are reviewed.
- Performance regressions are evaluated.
- The compatibility registry is updated.
- The feature appears in the public conformance report.

Code completion is not feature completion.

## **53. Outstanding design decisions**

The following decisions require validation before the specification becomes a frozen implementation contract.

| Decision                         | Required evidence                         |
| -------------------------------- | ----------------------------------------- |
| PostgreSQL physical partitioning | Comparative workload benchmarks           |
| Dual raw/JSONB representation    | Storage and WAL measurements              |
| CAS allocation strategy          | Failover and restore correctness          |
| Mutation sequence design         | Consistency and DCP tests                 |
| SQL++ parser implementation      | Grammar coverage prototype                |
| Durability mapping               | Reference and fault-injection evidence    |
| Exact upstream test commits      | Repository and licence audit              |
| Supported SDK versions           | Reference integration results             |
| Commercial licensing             | Legal review                              |
| Six-month delivery scope         | Team capacity and design-partner workload |

No upstream tests have been cloned or executed as part of writing this specification. The repository inventory comes from the preceding research, and the proposed test counts, performance targets, commercial prices and delivery schedule remain unvalidated engineering assumptions.

The architectural decisions I have made are to use native PostgreSQL without mandatory extensions, target Couchbase 7.6 first, separate the conformance repository, prioritise workload-specific certification and defer mobile and active-active replication.

## **54. Final product mandate**

CouchCorner shall be developed around four measurable commitments.

**Connect**

Existing Couchbase SDKs work without modification.

**Prove**

Independent tests demonstrate equivalent behaviour.

**Migrate**

Customer data moves through a verified, controlled process.

**Save**

Equivalent workloads operate at materially lower total cost.

The order matters.

Build `couchcorner-conformance` first. Build the Elixir protocol engine second. Implement PostgreSQL-backed semantics against failing tests. Qualify real customer workloads before expanding feature coverage.

**CouchCorner is not finished when it resembles Couchbase. It is finished when a customer can safely stop paying for Couchbase.**