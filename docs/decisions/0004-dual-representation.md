# 0004 - Keep both the raw payload and a JSONB representation

- Status: accepted, under measurement
- Date: 2025-01-16
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Deciders: storage, query

## Context

KV clients can store any bytes. JSON documents, however, need querying and indexing. PostgreSQL
JSONB is excellent at the second job and unsuitable for the first:

- duplicate object keys are collapsed;
- number formatting and precision markers are normalised;
- invalid UTF-8 is rejected;
- top-level scalars and binary values are not representable;
- byte-identical round-trip is not possible.

## Decision

`cc_data.documents` stores `body_raw BYTEA NOT NULL` and `body_json JSONB NULL`. Both are written
in a single statement so they cannot disagree. `body_json` is NULL exactly when the payload is
not valid JSON. KV reads return `body_raw`. SQL++ reads use `body_json` and, for predicates that
require it, `body_json IS NOT NULL`.

Setting a document that is valid JSON but whose JSONB round-trip would change observable bytes
still stores the raw payload; KV reads are therefore exact, and query semantics follow JSONB.

## Costs

- Roughly 1.6x storage for JSON payloads in the reference workload (1 KB average document).
- Two values to write per mutation, with TOAST overhead for large documents.
- Extra WAL per mutation.

## Evidence required to revisit

Storage and WAL measurements from the 10M-document benchmark, plus an SDK round-trip suite that
demonstrates no client depends on byte-exact JSON retrieval.
