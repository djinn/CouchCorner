# 0009 — Authentication and authorisation

Status: accepted, Date: 2025-01-17

Author: Supreet Sethi <supreet.sethi@gmail.com>

## Context

Certified Couchbase SDKs authenticate with SASL. The mechanisms they actually negotiate are
PLAIN (over TLS), SCRAM-SHA-256 and, less commonly, SCRAM-SHA-512. The specification requires
salted verifiers, no plaintext storage, no credentials in logs, configurable rate limits and
authorisation at cluster, bucket, scope and collection level (§16).

Two constraints shape the design:

* **The security tables are ordinary PostgreSQL tables.** Operators will read them, back them
  up and restore them into other installations. A verifier that is portable — one that can be
  replayed against the same user on another server — is a liability.
* **Authentication happens on every new connection.** An SDK pool may open dozens of connections
  per second after a network blip. The mechanism has to be cheap enough that this is not an
  outage, and expensive enough that guessing is not viable.

## Decision

### Mechanisms

* SCRAM-SHA-256 and SCRAM-SHA-512, implemented in `CouchCorner.Auth.Scram` as an RFC 5802 state
  machine. The implementation is checked against the RFC 7677 test vector byte for byte.
* PLAIN, verified against a PBKDF2-HMAC-SHA-256 verifier. PLAIN is advertised and accepted only
  on a TLS listener. A plaintext gateway answers `SASL_LIST_MECHS` without PLAIN and refuses a
  PLAIN authentication with `NOT_SUPPORTED`.
* Nothing else is advertised. Mechanism names are a closed set; `SASL_LIST_MECHS` is generated
  from the same set the server can actually complete.

### Verifier storage

| Credential | Format |
| --- | --- |
| PLAIN | `pbkdf2-sha256$<iterations>$<salt-b64>$<key-b64>`, 210,000 iterations, 16-byte salt, 32-byte key |
| SCRAM | `<iterations>$<salt-b64>$<stored-key-b64>$<server-key-b64>`, 15,000 iterations, 16-byte salt |

One salt per user is shared across the three verifiers. The salt is public in SCRAM, and sharing
it means password rotation is one salt generation rather than three. Salt reuse across
*mechanisms* is not a weakness; salt reuse across *users* would be, and every user gets their
own.

SCRAM uses 15,000 iterations. That is the reference server's observable cost and the value SDK
tuning assumes. Raising it is a configuration change (`:cc_auth, :password_iterations` affects
PLAIN; SCRAM iterations are stored per verifier, so rotation changes them per row) rather than a
deployment flag, because the iteration count is part of each verifier, not of the server.

### No user enumeration

An unknown user gets a **decoy verifier**: a deterministic salt derived from the user name, a
random stored key and server key, and the same iteration count. The server-first message has the
same shape and the same cost. The exchange fails at `client-final` with `invalid-proof`. The
error message is never `unknown-user`, and `Users.authenticate/3` burns the same PBKDF2 work for
an unknown user as for a known one.

Disabled users get the same treatment. The audit trail distinguishes `unknown_user` from
`disabled` for the operator; the client sees one answer.

### Rate limiting

A fixed-window limiter in ETS (`CouchCorner.Auth.Limiter`), keyed by remote address and by user
name. The counters are deliberately in memory: a restart clears them, which is acceptable
because every attempt still pays for the KDF. A limiter that stores state in PostgreSQL would
add a write per failed login and become a denial-of-service vector of its own.

The limiter fails open if its ETS table is missing (a supervisor restart). Authentication still
happens; only the throttle is briefly absent. The alternative — turning a table restart into a
total authentication outage — is worse.

### Authorisation

`cc_security.users.roles` holds cluster-wide roles; `cc_security.grants` holds the same role
names scoped to a bucket, scope or collection. Resources are matched by **name**, so a grant
survives a collection being dropped and re-created under the same name. Role implication is an
explicit table (`Roles.@implies`), not a wildcard: a new action in a later release is not
silently granted to `bucket_admin`.

Every resolved namespace in a query is checked. Authorisation happens before compilation, and
the compiler receives only namespaces the caller was allowed to resolve (see the prepared-plan
cache bug fixed in 0.8.0, which is exactly the failure mode this ordering prevents).

### Audit

Authentication and administrative changes are written to `cc_security.audit_log`. Writes are
best-effort: a failure is logged at error level and swallowed. Detail maps pass through the same
redaction as error details, so a caller that passes a `password` key still does not put it on
disk.

### No credential cache

Verifiers are read per authentication. A cache would keep a second copy of the material and,
more importantly, would keep an old password working after `set_password`. The query is a single
indexed row; the KDF dominates.

## Consequences

* `cc_protocol`'s session must know whether its listener is TLS before it advertises mechanisms.
  This is a listener property, not a session property, and is passed in when the session starts.
* Password rotation is an online operation: new verifiers are written in one `UPDATE`, and
  sessions that authenticated with the old password keep their already-authorised state until
  they reconnect. That matches the reference behaviour and is documented in
  `docs/operations.md`.
* The 15,000-iteration SCRAM verifier is weaker than the 210,000-iteration PLAIN verifier. This
  is visible in the table above on purpose; raising the SCRAM count is a supported rotation, and
  the compatibility profile does not claim a specific work factor.

## Alternatives rejected

* **bcrypt or Argon2id for PLAIN.** Both need a NIF or an external library. Shipping a native
  dependency inside a database server is a platform-packaging and supply-chain decision that
  should be made deliberately, not as a side effect of adding login.
* **Caching verifiers in ETS.** See above: stale credentials and a second copy of secrets.
* **Locking accounts after N failures.** An easy denial of service against a shared `application`
  user, and not reference behaviour.
* **LDAP / external identity.** Deferred to P2 by the specification; the `Users` module boundary
  is where it would attach.
