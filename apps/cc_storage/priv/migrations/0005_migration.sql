-- 0005_migration.sql
-- Offline and online migration bookkeeping. A checkpoint is committed in the same transaction as
-- the mutations it describes, so a crashed worker can resume without replaying or skipping.

CREATE TABLE IF NOT EXISTS cc_migration.jobs (
    id              UUID PRIMARY KEY,
    mode            TEXT NOT NULL CHECK (mode IN ('offline', 'online', 'shadow', 'canary', 'reverse')),
    source          TEXT NOT NULL,
    target_bucket   TEXT NOT NULL,
    state           TEXT NOT NULL DEFAULT 'planned'
                    CHECK (state IN ('planned', 'running', 'paused', 'verifying', 'complete', 'failed', 'cancelled')),
    started_at      TIMESTAMPTZ,
    finished_at     TIMESTAMPTZ,
    documents_total BIGINT NOT NULL DEFAULT 0,
    documents_done  BIGINT NOT NULL DEFAULT 0,
    bytes_total     BIGINT NOT NULL DEFAULT 0,
    bytes_done      BIGINT NOT NULL DEFAULT 0,
    last_error      TEXT,
    options         JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS cc_migration.checkpoints (
    migration_id       UUID NOT NULL REFERENCES cc_migration.jobs(id) ON DELETE CASCADE,
    bucket_id          BIGINT NOT NULL,
    vbucket            SMALLINT NOT NULL CHECK (vbucket >= 0 AND vbucket < 1024),
    source_vbucket_uuid NUMERIC(20,0) NOT NULL,
    sequence_number    NUMERIC(20,0) NOT NULL,
    snapshot_start     NUMERIC(20,0),
    snapshot_end       NUMERIC(20,0),
    updated_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (migration_id, bucket_id, vbucket)
);

-- Verification results are stored per partition so that a failed verification can be resumed
-- and so that the report can show exactly which range disagreed.
CREATE TABLE IF NOT EXISTS cc_migration.verifications (
    id             BIGSERIAL PRIMARY KEY,
    migration_id   UUID NOT NULL REFERENCES cc_migration.jobs(id) ON DELETE CASCADE,
    partition_no   INTEGER NOT NULL,
    partition_count INTEGER NOT NULL,
    documents      BIGINT NOT NULL DEFAULT 0,
    checksum       TEXT NOT NULL,
    mismatches     INTEGER NOT NULL DEFAULT 0,
    sample         JSONB NOT NULL DEFAULT '[]'::jsonb,
    started_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    finished_at    TIMESTAMPTZ,
    UNIQUE (migration_id, partition_no)
);

-- Provenance for imported fixtures and imported test material. Licence state is data, not a
-- comment, so an import cannot bypass the audit by editing a document.
CREATE TABLE IF NOT EXISTS cc_migration.provenance (
    id             BIGSERIAL PRIMARY KEY,
    source_id      TEXT NOT NULL,
    repository     TEXT NOT NULL,
    commit_hash    TEXT NOT NULL,
    file_path      TEXT NOT NULL,
    spdx_license   TEXT NOT NULL,
    modification   TEXT NOT NULL DEFAULT 'none',
    approval       TEXT NOT NULL DEFAULT 'pending'
                   CHECK (approval IN ('pending', 'approved', 'restricted', 'rejected')),
    recorded_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (source_id, commit_hash, file_path)
);
