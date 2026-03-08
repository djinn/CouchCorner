# ADR 0015: Indexes are expressions the compiler generates, built one partition at a time

- Status: accepted
- Date: 2025-11-14
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Layer: L10 (`cc_index`)

## Context

A Couchbase secondary index is a list of SQL++ expressions, optionally filtered by a condition,
scoped to one collection. PostgreSQL offers the same shape — an expression index with a partial
index predicate — but the details do not line up by themselves:

- the documents table is partitioned by hash, and a partitioned index cannot be built
  concurrently in one statement;
- an index expression and a predicate must be `IMMUTABLE`, and SQL++ comparison semantics need
  helpers that PostgreSQL does not call immutable;
- Couchbase index names are per collection, PostgreSQL index names are per schema;
- `CREATE INDEX` succeeding says nothing about whether queries still return the same rows.

## Decisions

### 1. There is one expression generator, and it is the compiler's

`cc_index` depends on `cc_sqlpp` and normalises a definition by calling
`CouchCorner.SQLPP.Compiler.Expressions`. It does not re-implement path traversal, type coercion
or function translation.

`cc_sqlpp` therefore cannot depend on `cc_index`. The executor reaches the index manager through
`Application.get_env(:cc_sqlpp, :index_manager)` and reports a typed `:unsupported_feature` error
when none is configured, so a build without the index layer still runs queries.

Two generators would diverge silently: an index built on `body_json -> 'a' -> 'b'` while queries
compile to `body_json -> 'a' ->> 'b'::jsonb` looks correct in the catalog and simply never
matches. One generator makes that impossible.

### 2. Physical names are derived, not allocated

The physical index name is `ccidx_` plus 24 hex characters of
`sha256(collection_id || "/" || name)`. It is stable across restarts and catalog restores, and a
rebuild targets the same object instead of accumulating `_1`, `_2` variants. Partition children
are derived the same way from the parent name and the partition name.

### 3. A build is per-partition, concurrent, and idempotent

`CREATE INDEX CONCURRENTLY` cannot run on a partitioned table, and a non-concurrent build on the
parent holds a lock for its whole duration. The supported route is used:

1. `CREATE INDEX CONCURRENTLY IF NOT EXISTS` on every partition;
2. `CREATE INDEX ... ON ONLY` the parent, which creates an invalid partitioned index immediately;
3. `ALTER INDEX ... ATTACH PARTITION` for each partition index.

The attached set is read before building, so a build interrupted half way resumes instead of
failing on an already-attached partition. Every statement is `IF NOT EXISTS`. When the documents
table has no partitions, a single ordinary concurrent index is built instead.

A `CREATE INDEX` statement cannot schema-qualify the index name (the index lands in the table's
schema); `DROP INDEX` and `ALTER INDEX` can, and do.

### 4. The predicate is the collection; expiry stays in the query

Logical expiry is a predicate every query already applies
(`expires_at IS NULL OR expires_at > now()`). It is deliberately *not* part of the index
predicate: a partial index predicate must be immutable and `now()` is not. Including it would
make the index unbuildable; approximating it with a constant would make the index wrong after the
first expiry.

### 5. Equality gets a sargable twin in filters only

The exact SQL++ comparison is a `CASE` expression that yields NULL when either operand is JSON
null. PostgreSQL cannot use an index through that wrapper. In a filter, where only truth matters,
the compiler emits `(exact) AND (left = right)`. The twin is false or NULL whenever the exact
form is NULL, and NULL is not true, so the set of rows is unchanged — but the planner can now use
an expression index for the plain equality.

This is not done in a value position, where `false` and `null` are different answers. A
conformance case asserts the eligibility through `EXPLAIN`.

Range comparisons are not given a twin: the SQL++ type order (null < boolean < number < string <
array < object) is not PostgreSQL's JSONB order, so a plain JSONB range would not be a
superset. Index-assisted ranges need a different index shape (a sortable key expression), which
is future work.

### 6. `to_jsonb` is wrapped once, for the types the compiler produces

PostgreSQL marks `to_jsonb(anyelement)` `STABLE`, because the polymorphic form also accepts
`timestamptz`. Index expressions and predicates must be `IMMUTABLE`, so every indexed SQL++
expression that mentions a literal was rejected with "functions in index predicate must be
marked IMMUTABLE".

`cc_system.cc_jsonb(anyelement)` is a one-line `IMMUTABLE` wrapper around `to_jsonb`, added by
migration `0006`. The compiler only passes text, numeric, boolean and jsonb to it, for which the
conversion genuinely is a pure function. The wrapper states that narrower fact in one place
instead of making every index expression ineligible. It is not for general use.

### 7. Comparison casts are guarded, not merely ordered

The same investigation found a latent query bug. `age > 30` where one document has
`"age": "unknown"` raised `invalid_text_representation`, because the numeric branch of the
type-ordered comparison was evaluated for a row whose rank did not match. PostgreSQL may evaluate
any branch of an `OR`. Each branch is now wrapped in a `CASE WHEN jsonb_typeof(...) = ...` guard,
so a cast that only makes sense for one type is unreachable rather than unlikely.

### 8. Compatibility is not claimed by creation

`CREATE INDEX` proves that the DDL parsed. The catalog field `compatibility` stays `unknown`
until the `index/` conformance suite has compared results before, during and after the lifecycle
— including a mutation that moves a document between indexed values. A duplicate index name is
refused (`12017`) rather than silently replacing the existing definition; a drop of an unknown
name is `12016`.

## Consequences

- Building an index on a large table takes as long as building 16 partition indexes, but it does
  not block writes.
- Index ranges are not accelerated yet. Equality and covering predicates are.
- `cc_index` cannot be used without `cc_sqlpp`. That is the intended direction: an index is a
  query expression.
- The immutable wrapper is a promise about the argument types. A future function that passes a
  timestamp through it would break the promise silently, so the wrapper is documented as
  compiler-internal.
