# CouchCorner Conformance

An independently executable compatibility suite for servers exposing the Couchbase binary
protocol. It can test Couchbase Server 7.6, CouchCorner, or anything else that speaks the
protocol; it imports no server code and reads no server-private files
(`docs/decisions/0002-conformance-separation.md`).

## Running

```sh
./run --target 127.0.0.1:11210 --user application --password hunter2 --bucket default
```

Common options:

| Option | Meaning |
| ------ | ------- |
| `--target HOST:PORT` | server under test (default `127.0.0.1:11210`) |
| `--reference HOST:PORT` | run the same cases against a reference and compare observations |
| `--suite NAME` | limit to `protocol`, `kv`, `cas`, `counters`, `expiration`, ... (repeatable) |
| `--id FRAGMENT` | limit to case ids containing the fragment (repeatable) |
| `--list` | print the corpus and exit |
| `--fail-fast` | stop at the first failing case |
| `--no-report` | do not write `reports/` |
| `--verbose` | print each failure as it happens |

Exit status: `0` all cases passed, `1` at least one failure, `2` the server was unreachable or
the run was not usable.

Credentials come from `--user`/`--password` or `CC_CONFORMANCE_USER` /
`CC_CONFORMANCE_PASSWORD`. The password is never written to a report.

## What a run produces

`reports/conformance-<timestamp>.json` is the machine-readable record; `.md` is the same run for
humans. `reports/conformance-latest.*` always point at the most recent run. Every failing case
also writes `reports/failures/<case-id>.json` in the reproduction-artifact shape from SPECS
section 30.4: setup, operations, expected, actual and classification.

The JSON report records the target endpoint, the reference endpoint (if any), the server's
`VERSION` string, per-step observations, invariant results and differential differences.

## Case format

Cases are YAML files under `cases/<suite>/` and follow SPECS section 29:

```yaml
id: CC-KV-CAS-0001
component: cc_kv
feature: compare_and_swap
priority: P0
provenance: {type: independently_authored, license: Apache-2.0}
requirements: {compatibility_level: C2, reference_version: "7.6"}
setup: {bucket: default, scope: _default, collection: _default}

steps:
  - operation: upsert
    key: customer-1
    value: {balance: 100}
    capture: {cas: initial_cas}

  - operation: replace
    key: customer-1
    cas: "${initial_cas}"
    value: {balance: 200}

  - operation: replace
    key: customer-1
    cas: "${initial_cas}"
    value: {balance: 300}
    expect_error: CAS_MISMATCH

  - operation: get
    key: customer-1
    expect: {balance: 200}

invariants:
  - failed_mutation_does_not_change_document
  - successful_mutation_changes_cas
```

Operations: `upsert`, `insert`, `replace`, `remove`, `get`, `getk`, `touch`,
`get_and_touch`, `increment`, `decrement`, `append`, `prepend`, `pipeline`, `noop`, `version`,
`hello`, `list_mechs`, `select_bucket`, `error_map`, `cluster_config`, `get_random_key`,
`unknown_opcode`, `sleep`. A case that needs an unauthenticated connection sets
`setup: {authenticated: false}`.

Assertions: `expect` (JSON document equality), `expect_value_b64`, `expect_flags`,
`expect_key`, `expect_missing`, `expect_error`, `expect_status`, `expect_granted`,
`expect_not_granted`, `expect_mechs_include`, `expect_mechs_known`, `expect_json_keys`,
`expect_json_field`, `expect_opcode_sequence`, `expect_status_sequence`.

Captures: `cas`, `value`, `value_b64`, `flags`, `key`, `status`. A captured value is referenced
later as `${name}`; a whole-field `${name}` keeps the value's type.

Values: mappings, lists and JSON scalars are sent as JSON with datatype 1; `datatype: raw` sends
the string as bytes; `value_b64` sends exact bytes.

Invariants: `successful_mutation_changes_cas`, `failed_mutation_does_not_change_document`,
`cas_values_are_unique`. A case whose invariants fail is a failure even if every step matched
its expectation.

## Classification

`PASS`, `FAIL`, `UNSUPPORTED` (declared in the case with `support: unsupported` and a reason),
`NOT_APPLICABLE` (declared as `applicability: internal_only`), `BLOCKED` (no connection),
`REFERENCE_FAILURE` (the case failed against the reference, so the case is wrong),
`NOT_RUN`, `FLAKY`. A failed step is never rewritten as another class.

## Differential comparison

With `--reference`, both servers run the same sequence. The comparator (`comparator.py`)
compares document bodies, statuses, flags, key echoes and CAS *equality relationships*. CAS
absolute values are normalised to per-run tokens because they are opaque; two writes that
shared a CAS must still share a token. Diagnostic error text is ignored because it is
server-specific. Nothing else is normalised: a changed number, a missing document, an extra
document or a different error category is always a difference.

## Self-checks

```sh
python3 -m unittest discover -s tests -v   # oracle, comparator and corpus self-tests
python3 tools/check_isolation.py           # the suite imports no server code
```

Both run in CI before any compatibility run. A broken oracle is worse than a failing test.

## Dependencies

Python 3.10+ and PyYAML. The binary protocol client (`memcached.py`) is implemented here rather
than delegated to the Couchbase SDK, so the suite can test bootstrap and framing details the SDK
hides, and so a framing bug in the server cannot cancel out against a shared encoder.
