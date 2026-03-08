# 0010 — Durability levels and replication profiles

Status: accepted, Date: 2025-03-11

Author: Supreet Sethi <supreet.sethi@gmail.com>

## Context

The binary protocol lets a client attach a durability requirement to a mutation: `majority`,
`majorityAndPersistActive` or `persistToMajority`, optionally with a timeout (framing extras,
`docs/decisions/0003-flexible-framing.md`). SDKs use these levels to implement "write, then read
from a replica" and to make failover predictable.

CouchCorner runs on stock PostgreSQL. A single primary commits a transaction to one node's WAL;
there is no replica acknowledgement unless the operator configured a synchronous standby. The
specification's invariant is explicit: **never advertise a guarantee that is not implemented**.
Silently downgrading `persistToMajority` to a local commit would produce exactly the failure mode
durability levels exist to prevent: an acknowledgement that does not survive a failover.

## Decision

Durability is resolved against a deployment **profile**, not per request.

| Profile | `majority` (1) | `majorityAndPersistActive` (2) | `persistToMajority` (3) |
| --- | --- | --- | --- |
| `single-primary` (default) | accepted | `DURABILITY_IMPOSSIBLE` | `DURABILITY_IMPOSSIBLE` |
| `synchronous-replica` | accepted | accepted | accepted |

* `majority` is accepted on a single primary because the only node holding the data has
  acknowledged the commit. There is no second copy to wait for.
* Levels 2 and 3 are about replica persistence. They are accepted only when the operator has
  declared that PostgreSQL has a synchronous standby (`synchronous_commit` and
  `synchronous_standby_names` configured). The profile is a declaration of the deployment that
  `docs/operations.md` tells the operator to verify.
* Level 0 (`none`) is always accepted.
* An unknown level (4 and above, or a non-integer) is `DURABILITY_INVALID_LEVEL`, which is a
  different error from `DURABILITY_IMPOSSIBLE`. A client bug and an unsupported guarantee should
  not look the same.
* The requester's timeout is advisory. It does not shorten a commit; timing out a commit does not
  un-commit it. The session is responsible for bounding the response time, and it must report an
  ambiguous outcome rather than invent one.

Unknown profile names raise `invalid_config` at boot. A gateway that cannot state its durability
guarantees must not serve.

## Consequences

* `cc_kv` checks every mutation before storage. A rejected level writes nothing (covered by a
  test).
* The management status endpoint and the assessor read `Durability.supported_levels/1`, so the
  documented matrix and the running process cannot disagree.
* Changing profiles is a restart. It is deliberately not a per-request option for production
  traffic; the option exists for tests and for the simulation endpoint.
* Online migration to a profile with a synchronous replica requires the operator to configure
  PostgreSQL first. The profile does not attempt to detect a standby at runtime: "the connection
  looks synchronous" is not the same as "a commit survived a failover", and a runtime probe would
  turn a configuration error into an intermittent one.
