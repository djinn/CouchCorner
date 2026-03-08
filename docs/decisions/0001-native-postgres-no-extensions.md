# 0001 - Native PostgreSQL, no mandatory extensions

- Status: accepted
- Date: 2024-08-21
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Deciders: platform

## Context

CouchCorner could use PostgreSQL extensions (Citus, TimescaleDB, plv8, pgvector, wal2json) or
plain PostgreSQL. Extensions reduce implementation effort but add an installation prerequisite,
a version coupling and, for some, a licence or operational constraint that conflicts with the
goal of "two mandatory runtime components".

## Decision

The initial release requires stock PostgreSQL 17 or later. No extension may be mandatory.
Optional accelerators (pgvector for vector indexes, `pg_trgm` for fuzzy matching) may be used
only when explicitly enabled and only for P2 features, and their absence must degrade to an
explicit unsupported error rather than a different answer.

## Consequences

- Partitioning, indexing and JSONB semantics must be implemented with core features.
- Logical replication and DCP streaming cannot depend on `wal2json`; the DCP producer reads a
  mutation journal written in the same transaction as each mutation.
- Installations on managed PostgreSQL with extension restrictions work unchanged.
- Storage overhead is higher than an extension-assisted design; accepted until benchmarks
  show otherwise (specification §53).

## Evidence required to revisit

Workload measurements showing a core-feature design cannot meet the L6 performance targets
within the two-component constraint.
