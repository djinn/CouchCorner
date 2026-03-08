# 0003 - Flexible framing is decoded, not guessed

- Status: accepted
- Date: 2024-12-11
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Deciders: protocol

## Context

Couchbase SDKs negotiate features in `HELLO`. Modern SDKs then use flexible framing (magic
`0x08` request, `0x18` response) for operations that carry durability requirements,
impersonation, tracing or server-side timing. A server that mishandles flex framing can still
pass naive tests, because the first wrong byte is often zero.

## Decision

Flexible framing is a distinct header layout, decoded only when the negotiated protocol allows
it:

| Offset | Standard request (`0x80`) | Flexible request (`0x08`) | Flexible response (`0x18`) |
| --- | --- | --- | --- |
| 2-3 | key length (u16) | framing extras length (u8), key length (u8) | same as request |
| 4 | extras length | extras length | extras length |
| 6-7 | vBucket id | vBucket id | status |
| 8-11 | total body length | total body length **including framing extras** | same |

Framing extras are a sequence of `(id:4, length:4)`-prefixed entries; when `length == 15`, a
second byte carries the remainder. Unknown frame ids are ignored, but malformed lengths are a
protocol error. A durability requirement frame is honoured only at levels the deployment can
actually provide.

We advertise a feature only after a test demonstrates the complete flow, including failure
paths. `SELECT_BUCKET`, `XATTR`, `XERROR`, `JSON`, `MUTATION_SEQNO`, `DUPLEX` and
`UNORDERED_EXECUTION` are advertised; `SNAPPY` and `TLS` are advertised conditionally.

## Consequences

- Codec tests include both magics for every body shape, plus a fixture captured from a real SDK
  handshake.
- Compression is not implemented; clients that require snappy are told so by omission rather
  than by silent corruption.
