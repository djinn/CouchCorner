# 0013 - The subdocument engine is a pure function over decoded JSON

- Status: accepted
- Date: 2025-08-06
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Deciders: compatibility, storage

## Context

Subdocument operations mutate a JSON document by path. SPECS section 12 requires that a
multi-path mutation is all-or-nothing: no partially applied mutation may ever become visible,
including to a concurrent reader.

The obvious implementation is to let storage execute each operation as it is parsed. That
couples three concerns that fail differently - path syntax, document semantics, and
transaction scope - and makes rollback a compensating write. A compensating write is only
correct if it itself cannot fail, which is not a property PostgreSQL offers.

## Decision

`CouchCorner.KV.Subdoc` is a pure module. It takes a decoded JSON value and a list of
operations and returns either `{:ok, updated_document, results}` or
`{:error, index, status}` where `index` is the position of the operation that failed.

* Path parsing (`Subdoc.Path`) is strict and total: every malformed path returns an error
  rather than a best-effort interpretation. Limits are the documented ones - 1024 bytes,
  depth 64, index 2^32-1.
* `mutate/2` folds over the operation list and halts at the first failure, discarding the
  partially updated value. Nothing survives except the failing index and status.
* Storage writes exactly once, under the row lock plus the `(collection, key)` advisory lock,
  and only for `{:ok, ...}`. No compensating statements exist.

Because the engine has no database dependency, its behaviour is tested exhaustively without a
running server (`subdoc_test.exs`, 23 tests) and the session tests only need to prove the
wire encoding.

## Consequences

**Error mapping.** The engine returns categorical statuses the SDKs distinguish:
`PATH_NOT_FOUND`, `PATH_EXISTS`, `PATH_MISMATCH`, `DOC_NOT_JSON`, `INVALID_PATH`,
`DELTA_INVALID`, `NUMBER_TOO_BIG`, `INVALID_COMBO`. Rarer codes are recorded in the `cc_core`
catalogue rather than invented locally.

**Flags and expiry survive a mutation.** A subdocument write is not a reason to clear the
document's flags or its TTL. `Documents.mutate_in/4` preserves both unless the caller
explicitly passes `:expiry`; overwriting them would be an unrelated side effect that a
conformance case would catch.

**Datatype becomes JSON.** A mutated document is JSON by construction, even if it arrived as
raw bytes that happened to parse. The datatype flag in the response reports JSON.

**ARRAY_INSERT takes its position from the path** (`tags[1]`), matching the documented wire
format. The alternative - a separate position field - does not exist on the wire and was
implemented first by mistake; the first conformance run against the engine was the evidence.

**A counter at a missing path creates the value** when the parent object exists, zero and
non-integer deltas are rejected rather than ignored, and int64 overflow is an error rather
than a wrap. These are reference behaviours, asserted explicitly rather than inferred.

**Failed lookups carry no value.** A multi-lookup result for a missing path has a zero length;
the client reports `None`, so no case can confuse "absent" with "empty string".
