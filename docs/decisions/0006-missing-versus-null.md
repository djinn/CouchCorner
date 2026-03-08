# 0006 - MISSING is a presence marker, not NULL

- Status: accepted
- Date: 2026-04-27
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Deciders: query

## Context

SQL++ distinguishes NULL (a value that exists and is null) from MISSING (no value). The
distinction is observable in comparisons, boolean evaluation, projection, aggregation,
`ORDER BY` and `IS` tests:

```
SELECT c.name, c.age IS MISSING AS absent, c.age IS NULL AS isnull FROM c
```

PostgreSQL's `jsonb -> 'age'` returns SQL NULL both when the key is absent and when the value is
JSON null. Compiling MISSING to SQL NULL therefore produces wrong answers, silently.

## Decision

The compiler tracks presence separately from value:

- A path expression `c.age` compiles to a pair: `(body_json -> 'age')` for the value and
  `(body_json ? 'age')` for presence.
- `IS MISSING` becomes `NOT (body_json ? 'age')`; `IS NULL` becomes
  `(body_json ? 'age' AND jsonb_typeof(body_json -> 'age') = 'null')`.
- Boolean evaluation treats MISSING as false and NULL as false, but they remain distinguishable
  in `IS` tests and in projection. Projection omits MISSING fields and includes NULL fields.
- Comparison with MISSING yields MISSING; aggregation ignores MISSING and NULL, with `COUNT(*)`
  counting rows rather than values.
- `ORDER BY` places MISSING after NULL, both after all concrete values, matching the reference
  ordering.

## Consequences

- Generated SQL is larger; the optimiser usually removes redundant presence checks.
- The semantic layer must reject constructs that would erase the distinction, and the test
  corpus contains explicit MISSING/NULL pairs for every operator and function.
