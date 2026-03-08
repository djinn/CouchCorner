# ADR 0014: SQL++ is compiled to one PostgreSQL query, and mutations go back through KV

- Status: accepted
- Date: 2025-10-08
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Layer: L9 (`cc_sqlpp`)

## Context

CouchCorner has to answer SQL++ statements with the same results, the same ordering and the same
error categories as Couchbase 7.6, on top of a PostgreSQL schema that stores documents as
(raw bytes, JSONB). Three questions had to be settled before the compiler could be written:

1. Who does the relational work — PostgreSQL or Elixir?
2. How is SQL++'s distinction between MISSING and JSON null represented in a system whose storage
   engine has one NULL?
3. What happens to a statement that mutates?

There was also a temptation to reach for a parser generator and a query framework. Both were
rejected: the grammar is small enough to write by hand, and a generated parser would have made
positioned error messages and the "no partial statement" rule harder rather than easier.

## Decisions

### 1. Every statement becomes exactly one `SELECT` with a single `result` column

The compiler emits `SELECT ... AS result` and PostgreSQL does filtering, joining, grouping,
sorting, limiting and aggregation. Elixir parses, compiles, binds and shapes rows. Nothing is
executed statement-by-statement in Elixir, so `LIMIT` cannot be applied before a filter, and a
sort is never done on a partial result.

The alternative — a Volcano-style iterator pipeline in Elixir — was rejected because it
reimplements, more slowly and less correctly, work PostgreSQL already does under a cost model.

### 2. MISSING is SQL NULL; JSON null is `jsonb` `'null'`

PostgreSQL's `->` already distinguishes an absent key (SQL NULL) from a key whose value is JSON
null (`jsonb` `'null'`). No sentinel value was invented.

- projection omits a field whose value is SQL NULL and keeps a field whose value is `'null'`;
- `IS MISSING` compiles to `IS NULL`, `IS NULL` compiles to
  `IS NOT NULL AND jsonb_typeof(x) = 'null'`;
- a comparison whose operand is JSON null yields SQL NULL, never false, because SQL++ says an
  unknown comparison is not false. This is a `CASE` wrapper around every comparison, not a
  property PostgreSQL gives us.

### 3. One definition of the SQL++ type order

`CouchCorner.SQLPP.Functions.sort_terms/1` defines MISSING < NULL < boolean < number < string <
array < object. It is used by `ORDER BY`, by `MIN`/`MAX`, and by range comparisons. PostgreSQL's
own JSONB ordering places objects above arrays and compares numbers as text in some contexts, so
using it directly would sort mixed-type results differently from the reference.

Range comparison needed care: the type rank must be compared *strictly*, otherwise `3 >= 3`
(equal ranks, different types) reports true before the same-type comparison is consulted.

### 4. Mutations compile to a `SELECT`, then write through `cc_kv`

`INSERT`, `UPSERT`, `UPDATE` and `DELETE` compile to a `SELECT` that returns the affected keys
(plus the new body, CAS and flags for `UPDATE`). The executor then applies those rows through
`cc_kv`. CAS allocation, the mutation journal, vBucket sequencing, logical expiry and flags
therefore have exactly one implementation. A second one, written in SQL, would have to be kept in
step with the first forever, and would diverge on the first bug fix.

`UPDATE` selects `cas::text` and the executor parses it, so a CAS never round-trips through
Postgrex's NUMERIC decoding as a Decimal.

Several `VALUES` rows in one `INSERT` are one statement: the rows are unioned with an explicit
ordinal and applied in written order, and a failure part-way is an error for the statement, not a
partial success.

### 5. Authorisation happens after compilation, on every execution

The executor compiles first (which resolves every keyspace), then authorises every referenced
keyspace for the action the statement requires, then binds and runs. Prepared statements store
the AST and the keyspaces — never a privilege — and `EXECUTE` re-authorises for the calling user.
Authorising before compilation would let a statement name a set of keyspaces that it did not use;
authorising once at `PREPARE` would let a cached plan carry a privilege.

Denials are decided for the whole set of referenced keyspaces, so the order of denials does not
disclose which collections exist.

Parameters are always bound as `($n::text)::jsonb`, never interpolated. A value that looks like
SQL remains a value; a conformance case asserts this with a string containing a `DROP TABLE`.

### 6. The parser is total and refuses ambiguity

The lexer ends in `:eof` or a positioned error. The parser has no error recovery: a statement is
either fully understood or rejected with a line and column. `a = b = c` is refused because SQL++
does not define its associativity, and guessing would make a client's bug look like a feature.

`SELECT DISTINCT ... ORDER BY x` compiles to `SELECT result FROM (...) AS q ORDER BY (q.result ->
'x')` because PostgreSQL requires an ORDER BY expression under DISTINCT to appear in the select
list. Ordering by a field that is not projected is refused explicitly rather than silently
dropped.

### 7. The query service is hand-written HTTP

`POST /query/service` and `GET /query/service` are served by `CouchCorner.Core.HTTP`, a small
HTTP/1.1 implementation with case-insensitive headers, `Content-Length` as the authority, chunked
bodies refused, keep-alive, and a correct `Content-Length` on every response. The endpoint count
is small and the shapes are fixed by the Couchbase API; the rules that matter are exactly the ones
worth writing explicitly.

Error responses carry a numeric code and a short message; PostgreSQL's own message stays in the
error details for operators but is never returned to a client, because it can name tables,
columns and literal values.

## Consequences

- Results are limited by PostgreSQL's planner. A statement that PostgreSQL cannot plan is an
  error with a mapped category, not a slow success.
- The type order is a hand-maintained definition. `Functions.sort_terms/1` is the only place it
  lives, and `cc_sqlpp` tests assert it is used by ordering, aggregation and comparison.
- Aggregates skip both MISSING and JSON null, which is two different predicates in SQL. A
  conformance case covers `MIN` over a mixed list containing `null` after the first
  implementation returned `null` instead of the smallest present value.
- Mutations pay for a select-then-write round trip. The alternative is a second mutation
  implementation, which is more expensive than a round trip.
- Prepared statements are a cache of syntax, not of privilege; a re-authorised `EXECUTE` costs a
  privilege lookup per execution.
