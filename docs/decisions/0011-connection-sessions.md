# 0011 — One process per connection, no per-request processes

Status: accepted, Date: 2025-06-04

Author: Supreet Sethi <supreet.sethi@gmail.com>

## Context

A binary-protocol connection must answer requests in order and must not let one client consume
unbounded memory or scheduler time. Two shapes are common:

* one process per request (spawn a task for each frame, collect replies);
* one process per connection that reads and answers frames synchronously.

The specification also forbids unbounded queues and per-document processes.

## Decision

One `:proc_lib` process per connection, owning one passive socket:

```
recv ──► append to bounded buffer ──► decode one frame ──► answer ──► repeat
```

* **Ordering is structural.** Responses are produced in the order frames were read, because
  there is exactly one reader and one writer.
* **Back-pressure is structural.** The socket is not read again until the current frame is
  answered. A slow storage call slows one connection, never creates a queue.
* **Bounded memory is structural.** The buffer is capped at twice the maximum frame size plus
  the header. A client that never completes a frame is disconnected rather than accumulated.
* **Failure is contained.** A malformed frame closes that connection. The session is linked to
  Ranch's connection supervisor and to nothing else; no listener state is shared.

The session is not a `GenServer`. There is no call interface and no mailbox to grow; frames
arrive from the socket, not from other processes.

## Consequences

* Pipelined requests are serialised. That is correct for the KV protocol: a client that sends
  `SET k` then `GET k` without waiting expects the GET to see the SET.
* A single connection cannot use multiple cores. SDKs open many connections, which is the
  intended parallelism model; a fan-out inside one connection would break ordering or
  reintroduce queues.
* Long-running protocol extensions (DCP streams, range scans) will need a deliberate design:
  they either yield between batches on the same process or move to an owned stream process
  whose output is ordered by a cursor. That decision is deferred until those layers exist.
* The session holds the authenticated user and selected bucket. There is no credential cache in
  `cc_auth`, but authorisation decisions are made against the user record loaded at
  authentication time for the life of the connection, as the reference server does.

## Alternatives rejected

* **Task per frame.** Needs a reorder buffer and a bound on outstanding tasks to keep ordering;
  both are queues by another name.
* **GenServer session with async replies.** Adds a mailbox without adding capability for a
  protocol that is already request/response.
* **Shared writer process.** Introduces a global bottleneck and a failure domain that spans
  connections.
