-- 0001_system.sql
-- System schema: migration bookkeeping, CAS allocation, mutation sequences and gateway
-- liveness. Nothing here is exposed through the Couchbase-compatible interfaces.

CREATE SCHEMA IF NOT EXISTS cc_catalog;
CREATE SCHEMA IF NOT EXISTS cc_data;
CREATE SCHEMA IF NOT EXISTS cc_security;
CREATE SCHEMA IF NOT EXISTS cc_migration;
CREATE SCHEMA IF NOT EXISTS cc_system;

-- CAS allocator (docs/decisions/0005-cas-allocation.md).
-- `last_cas` is the high-water mark of the current epoch's 48-bit value space. A gateway
-- reserves a block; tokens are `epoch << 48 | value` and are never reissued.
CREATE TABLE IF NOT EXISTS cc_system.cas_allocator (
    id          SMALLINT PRIMARY KEY DEFAULT 1 CHECK (id = 1),
    last_cas    NUMERIC(20,0) NOT NULL DEFAULT 0 CHECK (last_cas >= 0),
    block_size  BIGINT NOT NULL DEFAULT 10000 CHECK (block_size > 0),
    epoch       INTEGER NOT NULL DEFAULT 1 CHECK (epoch >= 1 AND epoch <= 65535),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO cc_system.cas_allocator (id) VALUES (1) ON CONFLICT DO NOTHING;

-- Per-vBucket mutation sequences, allocated inside the mutating transaction so that sequence
-- order agrees with commit order (docs/decisions/0007-mutation-sequences.md).
CREATE TABLE IF NOT EXISTS cc_system.mutation_sequences (
    bucket_id    BIGINT NOT NULL,
    vbucket      SMALLINT NOT NULL CHECK (vbucket >= 0 AND vbucket < 1024),
    last_seqno   NUMERIC(20,0) NOT NULL DEFAULT 0 CHECK (last_seqno >= 0),
    vbucket_uuid BIGINT NOT NULL,
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (bucket_id, vbucket)
);

-- Gateway liveness. Used by `couchcorner doctor` to refuse CAS epoch changes while gateways
-- are attached.
CREATE TABLE IF NOT EXISTS cc_system.gateways (
    node_name       TEXT PRIMARY KEY,
    advertised_host TEXT NOT NULL,
    version         TEXT NOT NULL,
    started_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    heartbeat_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS gateways_heartbeat_idx ON cc_system.gateways (heartbeat_at);

-- Key/value settings that must survive restarts (feature flags, deployment profile).
CREATE TABLE IF NOT EXISTS cc_system.settings (
    key        TEXT PRIMARY KEY,
    value      JSONB NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Query fingerprints for diagnostics. Bounded by the maintenance worker; literals are never
-- stored (the fingerprint is the normalised statement hash).
CREATE TABLE IF NOT EXISTS cc_system.query_fingerprints (
    fingerprint  TEXT PRIMARY KEY,
    statement    TEXT NOT NULL,
    calls        BIGINT NOT NULL DEFAULT 0,
    total_ms     NUMERIC(20,3) NOT NULL DEFAULT 0,
    max_ms       NUMERIC(20,3) NOT NULL DEFAULT 0,
    last_error   TEXT,
    last_seen_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS query_fingerprints_last_seen_idx
    ON cc_system.query_fingerprints (last_seen_at);
