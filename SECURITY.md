# Security policy

## Reporting a vulnerability

Report suspected vulnerabilities privately to security@couchcorner.dev. Do not open a public
issue. We acknowledge within three working days and aim to provide an assessment within ten.

## Supported versions

| Version | Security fixes |
| --- | --- |
| 0.9.x | Yes |
| 0.8.x | Until 2027-03-31 |
| Earlier | No |

## Design commitments

These are engineering constraints, not marketing claims. Each has a corresponding test or
review item in `docs/security-review.md`.

1. **Two runtime components.** Only the CouchCorner gateway and PostgreSQL are required.
2. **No plaintext by default.** Production configuration must set `CC_ALLOW_PLAINTEXT=false`
   and provide certificates; the gateway refuses to start in `prod` otherwise.
3. **No credential exposure.** Passwords are stored as algorithm-tagged salted verifiers
   (PBKDF2-HMAC-SHA-256 for PLAIN, SCRAM verifiers for SCRAM). Credentials never appear in
   logs, command lines, query strings, telemetry attributes or error responses.
4. **Parameterisation only.** SQL++ never reaches PostgreSQL as interpolated text. Every value
   is a bind parameter; every identifier is resolved through the catalog and quoted.
5. **Namespace authorisation.** Every resolved namespace - including joins, subqueries,
   prepared statements, secondary index metadata and error text - is authorised before
   execution.
6. **Bounded resources.** Per-connection in-flight limits, global concurrency limits, frame
   size limits, decompression limits, prepared statement cache bounds and query deadlines are
   enforced, and exceedances produce explicit errors rather than growth.
7. **No invented statistics.** The management API does not fabricate Couchbase operational
   metrics. Where a compatible field cannot be computed, it is documented as unsupported.

## Threat model summary

In scope: unauthenticated network attackers against the KV, query and management ports;
authenticated tenants attempting cross-namespace access; malicious documents and subdocument
paths; malformed or oversized protocol frames; compression bombs; SQL injection through SQL++
values, identifiers or parameters; resource exhaustion through connection, query or request
flooding.

Out of scope: compromise of the PostgreSQL host, compromise of the Elixir release signing
key, and side-channel attacks against PostgreSQL itself.

## Dependency and supply chain

- Dependencies are pinned in `mix.lock`.
- The conformance corpus records provenance, licence and commit for every imported test.
- Release artifacts are built from a clean tree; `make sbom` produces a dependency inventory.
- Copyleft tooling (for example testssl.sh) is used only as isolated development
  infrastructure and is never linked into the server.
