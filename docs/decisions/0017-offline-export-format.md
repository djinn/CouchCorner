# ADR 0017: An export is a file format, not a copy of this database

- Status: accepted
- Date: 2026-01-08
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Layer: L12 (`cc_migration`)

## Context

The specification names offline migration as the P0 migration mode: quiesce the source, export,
import, verify. Online migration needs a DCP consumer and is a later layer. Two constraints from
the specification shape the format:

* Verification must cover document payloads, binary fidelity, expiration values and document
  counts, and must use partitioned checksums so that a dataset larger than memory can be checked.
* No document payload, query literal or credential should leave the customer's environment by
  default. An export that is only ever read by the two servers is the safest shape.

The export therefore has to be readable by a different process, on a different machine, possibly
a different version of this server, and it has to fail loudly and locally when a file is damaged.

## Decisions

### 1. Base64 for keys and bodies; nothing is decoded and re-encoded on the way through

A KV client may write a body that is not valid UTF-8, and `cc_data.documents` stores it in
`body_raw` exactly as written (ADR 0004). An exporter that parsed JSON would silently convert
`{"a":1}` to `{"a": 1}`, lose duplicate keys, and reject a binary document outright. Base64 says
"these are bytes" and leaves the judgement to nobody.

The same applies to keys. A document key is a byte string; base64 keeps a key with a zero byte or
an invalid sequence representable in a text file that `jq` can still read.

### 2. Expiry is an absolute Unix millisecond value

A relative TTL means "this much longer from now". Exported as 3600, imported a week later, it
would mean a week and an hour, not the remaining time. The export stores
`floor(epoch(expires_at) * 1000)`, and the import converts back to a timestamp. An expiry that
has already passed imports as an expired document: that is the faithful representation, not a
reason to drop the row.

### 3. Records are newline-delimited JSON in fixed-size chunks with a SHA-256 per chunk

One file per collection would need to be read whole to be verified. Instead records are written
in chunks (500 by default, configurable), each chunk hashed, and the hash recorded in
`manifest.json`. Damage is then located at a chunk, not at "the export", and the importer can
stop at the damaged chunk with everything before it written and verified.

Newline-delimited JSON rather than one JSON array is what makes a chunk appendable and a line
recoverable: an array is only valid once its closing bracket is written.

### 4. The import verifies before it writes, and checkpoints after it writes

Each chunk is hashed on read and compared with the manifest before any row from it is inserted.
After the insert succeeds, `import.checkpoint` records the next chunk index. Those two choices,
in that order, give the property the specification asks for: an interrupted migration resumes
from the last verified chunk, and a re-run is safe.

The default conflict behaviour is `ON CONFLICT DO NOTHING`, because the common case is resuming
or repeating an import, and "insert a duplicate" is never what is wanted. `on_conflict: :replace`
exists for a rehearsal against a target that already has data; it is not the default because
overwriting silently is the more dangerous of the two.

### 5. Documents are written raw, with a fresh CAS

The import writes `body_raw`, `datatype` and `flags` as exported, and `body_json` only when the
body is valid JSON — using PostgreSQL's parser as the definition of valid. A body that is not
JSON keeps `body_json` NULL, which is exactly how KV stores a binary document.

The CAS is newly allocated. A CAS from another cluster is an identity claim that means nothing
here, and reusing it would let a stale client from the source cluster satisfy a compare-and-swap
on the target. Document identity in an import is the key; the CAS is this cluster's business.

The import consequently writes through the storage layer rather than `cc_kv`: there is no
mutation event, no journal row and no sequence allocation for a document that never had one. An
import is a bulk load, not a client write.

### 6. Verification has two halves, and only one of them is about files

`verify/1` proves the files hash correctly. It says nothing about whether they were imported, or
imported faithfully.

`verify_imported/2` reads each chunk, verifies its hash, then compares every record with the
stored document: SHA-256 of the body, datatype, flags and absolute expiry. It reports missing
keys, mismatched field lists and a surplus count. The comparison is per chunk for the same reason
the hash is: memory stays bounded by the chunk.

CAS is deliberately not compared, and the surplus count is a count rather than a list: an import
can only add keys, and listing every key the export has never heard of would require reading the
whole collection to produce a diagnostic.

## Consequences

* An export directory is portable between machines and between processes. `verify/1` is safe to
  run anywhere; it reads only the files.
* The format is versioned (`couchcorner-export/1`) and an unknown version is refused outright,
  before any row is written. Half-importing a format from the future is worse than refusing it.
* A manifest is editable, so `verify/1` catches accidental damage, not a determined forger. The
  threat model is a truncated file or a bad copy, not an adversary.
* Online migration, shadow replay and reverse replication are not covered by this ADR. They need
  a DCP consumer with per-vBucket checkpoints committed atomically with the mutations they
  represent, which is a different mechanism with a different failure mode.
* The assessor (§21) shares the export's principle — no payload leaves the environment — but not
  its code. Its report schema and discovery inputs are still open work.
