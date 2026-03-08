# 0012 - The conformance oracle is tested like production code

- Status: accepted
- Date: 2025-07-02
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Deciders: compatibility

## Context

A compatibility suite produces a verdict. If the comparator or the normalisation rules are
wrong, the verdict is wrong in the most damaging direction: a target defect is reported as a
pass. The suite is also the only evidence the project offers for its central claim, so an
unexamined oracle is a credibility risk rather than a testing convenience.

Two specific hazards appeared while building the first corpus:

* CAS tokens are opaque and differ between servers and runs. Comparing them literally makes
  every differential run fail; normalising them to a constant hides a lost update. The only
  correct treatment is to preserve equality relationships.
* Error text is server-specific, but error categories are not. Ignoring the whole error response
  hides an incorrect category; comparing the text creates noise.

## Decision

The runner, comparator and normalisation rules are covered by server-independent self-tests
(`conformance/tests/`) that run before every compatibility run. The comparator compares:

* exactly: document bodies (JSON value or exact bytes), flags, key echoes, status names,
  response ordering and the number of responses to a pipelined request;
* relationally: CAS values, by replacing each distinct value with a token assigned in order of
  first appearance per run;
* not at all: diagnostic error text and execution timings.

A case that fails against the reference is classified `REFERENCE_FAILURE` and is not counted
against the target. A case that is expected to fail because the feature is absent must declare
`support: unsupported` with a reason and is reported as `UNSUPPORTED`; it is never silently
skipped.

## Consequences

- The oracle can be wrong, but it cannot be wrong silently: the self-tests fail first.
- Adding a normalisation rule requires a self-test showing what it preserves and what it still
  detects.
- The corpus can be validated without a server (`--list`, structural validation, provenance
  checks), so a malformed case is a build failure rather than a confusing run failure.
- Differential runs require a pinned reference; until one is available in CI, the report says
  "target-only run" instead of implying a comparison happened.

## Evidence

The first corpus found two defects that the unit suites had missed: the server dropped the SCRAM
server-final signature (`v=`) that clients verify, and APPEND/PREPEND ignored the CAS carried on
the wire. Both were invisible to round-trip tests written against the same assumptions as the
server.
