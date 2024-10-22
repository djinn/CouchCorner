-- 0003_documents.sql
-- Document storage. Two representations are kept (docs/decisions/0004-dual-representation.md):
--   body_raw  - byte-exact payload for KV fidelity, always present
--   body_json - queryable representation, NULL when the payload is not valid JSON
-- They are written by a single statement per mutation, so they cannot disagree.

CREATE TABLE IF NOT EXISTS cc_data.documents (
    collection_id BIGINT NOT NULL,
    document_key  BYTEA NOT NULL,
    vbucket       SMALLINT NOT NULL CHECK (vbucket >= 0 AND vbucket < 1024),

    body_json     JSONB,
    body_raw      BYTEA NOT NULL,

    datatype      SMALLINT NOT NULL DEFAULT 0 CHECK (datatype >= 0),
    flags         BIGINT NOT NULL DEFAULT 0
                  CHECK (flags >= 0 AND flags <= 4294967295),

    cas           NUMERIC(20,0) NOT NULL CHECK (cas >= 0 AND cas <= 18446744073709551615),
    expires_at    TIMESTAMPTZ,

    xattrs        JSONB NOT NULL DEFAULT '{}'::jsonb,

    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),

    PRIMARY KEY (collection_id, document_key)
) PARTITION BY HASH (collection_id, document_key);

-- 16 physical partitions. The specification §10.4 requires this to be benchmarked against
-- alternatives before being frozen; the layout is deliberately changeable because documents
-- are addressed by (collection_id, key) through every access path.
DO $$
BEGIN
    FOR i IN 0..15 LOOP
        EXECUTE format(
            'CREATE TABLE IF NOT EXISTS cc_data.documents_p%s
             PARTITION OF cc_data.documents
             FOR VALUES WITH (MODULUS 16, REMAINDER %s)',
            i, i
        );
    END LOOP;
END $$;

-- Logical expiry is enforced in every read/write predicate; this index exists only so that the
-- asynchronous cleanup worker can find candidates without scanning.
CREATE INDEX IF NOT EXISTS documents_expiration_idx
    ON cc_data.documents (expires_at)
    WHERE expires_at IS NOT NULL;

CREATE INDEX IF NOT EXISTS documents_collection_idx
    ON cc_data.documents (collection_id);

-- Mutation journal, read by the DCP producer and by observe/sequence queries. Written in the
-- same transaction as the document mutation, and carrying the same sequence number that was
-- allocated for it.
CREATE TABLE IF NOT EXISTS cc_data.mutations (
    id            BIGSERIAL PRIMARY KEY,
    bucket_id     BIGINT NOT NULL,
    vbucket       SMALLINT NOT NULL CHECK (vbucket >= 0 AND vbucket < 1024),
    seqno         NUMERIC(20,0) NOT NULL CHECK (seqno > 0),
    collection_id BIGINT NOT NULL,
    document_key  BYTEA NOT NULL,
    operation     CHAR(1) NOT NULL CHECK (operation IN ('u', 'd', 'e')),
    cas           NUMERIC(20,0) NOT NULL,
    expires_at    TIMESTAMPTZ,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (bucket_id, vbucket, seqno)
);

CREATE INDEX IF NOT EXISTS mutations_stream_idx
    ON cc_data.mutations (bucket_id, vbucket, seqno);

CREATE INDEX IF NOT EXISTS mutations_created_idx
    ON cc_data.mutations (created_at);

-- Tombstones are not needed for correctness because the journal records deletions, but DCP
-- consumers resuming from a sequence need to distinguish "deleted" from "never existed". The
-- journal row is that distinction: KV reads never consult it.
