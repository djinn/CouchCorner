# 0008 - The console ships as server-rendered pages before LiveView

- Status: accepted (temporary)
- Date: 2026-11-05
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Deciders: platform, frontend

## Context

The specification calls for a Phoenix LiveView management console. The console is P1: SDK
compatibility and query correctness take precedence, and every dependency added to the release
is a dependency operators must audit and patch.

Phoenix LiveView would add roughly twenty transitive packages and a WebSocket surface to the
release at a point where the operational pages only need to render tables and trigger
administrative actions.

## Decision

`cc_web` renders the console with Plug and server-side string templates, served from the
existing management listener and protected by the same authentication and RBAC as the REST API.
It covers dashboard, explorer, document browser, query workbench, index manager, security,
migration, compatibility and diagnostics.

The console is read-mostly and each interactive action is a normal authenticated form POST with
CSRF protection. LiveView is revisited when the console needs continuous server push (live
build progress, streaming query output), not before.

## Consequences

- No WebSocket endpoint, no Phoenix dependency tree, no additional TLS surface.
- Interaction latency is a page load; acceptable for administrative tasks.
- The template layer is ours to maintain; it is small and tested with the same conformance
  checks as the REST endpoints that back it.
