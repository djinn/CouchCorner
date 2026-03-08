# 0002 - Conformance is a separate, independent repository

- Status: accepted
- Date: 2024-08-07
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Deciders: platform

## Context

Compatibility claims are only credible if the test suite could embarrass the implementation. A
suite that imports server internals, helper modules or schema constants cannot: it will keep
passing while external behaviour changes.

## Decision

The conformance suite is independently executable and imports no CouchCorner code. It talks to
servers through public interfaces only (the binary protocol, the query HTTP API, the management
HTTP API and official SDKs). It must be able to test Couchbase, CouchCorner, or any other server
that exposes the same interfaces.

During early development it lives in `conformance/` so a single clone is convenient. The
directory is a self-contained project with its own dependency manifest, and the build treats it
as extractable to `couchcorner-conformance` without code changes. CI runs it from its own
working directory with the umbrella absent from the path.

## Consequences

- Duplicated vocabulary (status codes, error names) is deliberate and is checked against
  captured reference behaviour rather than against server source.
- The server cannot "fix" a test by exporting internals.
- Every test records provenance: independently authored, adapted from a permissively licensed
  upstream test, or observed from the reference server.

## Enforcement

`conformance/tools/check_isolation.py` fails if any file under `conformance/` imports
`CouchCorner`, references `apps/`, or reads `priv/`.
