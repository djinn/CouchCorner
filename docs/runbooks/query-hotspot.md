# Runbook: query latency regression

1. `GET /couchcorner/v1/queries/slow?limit=20` returns fingerprints, not literals, with the
   latency decomposition (parse, compile, acquire, execute, encode).
2. If `compile` dominates, the prepared statement cache is missing. Check
   `cc_query_prepared_cache_hit_ratio`.
3. If `acquire` dominates, the query pool is exhausted: check `cc_pg_pool_waiting` and whether a
   long-running query is holding connections.
4. If `execute` dominates, `couchcorner translate '<statement>'` prints generated SQL; run
   `EXPLAIN (ANALYZE, BUFFERS)` for the same plan through the diagnostics endpoint.
5. If `encode` dominates, the result set is too large for one response. Clients should use
   `LIMIT`; the server streams but does not buffer.
