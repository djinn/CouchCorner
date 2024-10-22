-- 0002_catalog.sql
-- Buckets, scopes, collections and index definitions. These are catalog entities, not data
-- partitions: a bucket is not a PostgreSQL database and a collection is not a table.

CREATE TABLE IF NOT EXISTS cc_catalog.buckets (
    id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name          TEXT NOT NULL UNIQUE CHECK (name <> '' AND length(name) <= 100),
    bucket_type   TEXT NOT NULL DEFAULT 'couchbase'
                  CHECK (bucket_type IN ('couchbase', 'memcached')),
    max_ttl_seconds BIGINT NOT NULL DEFAULT 0
                  CHECK (max_ttl_seconds >= 0 AND max_ttl_seconds <= 2147483647),
    manifest_uid  NUMERIC(20,0) NOT NULL DEFAULT 0 CHECK (manifest_uid >= 0),
    quota_bytes   BIGINT CHECK (quota_bytes IS NULL OR quota_bytes > 0),
    -- Monotonic allocator for scope/collection protocol IDs. Couchbase reserves low IDs for
    -- _default (0) and _system (1..7); application collections start at 8.
    next_protocol_uid BIGINT NOT NULL DEFAULT 8 CHECK (next_protocol_uid >= 8),
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS cc_catalog.scopes (
    id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    bucket_id    BIGINT NOT NULL REFERENCES cc_catalog.buckets(id) ON DELETE CASCADE,
    protocol_uid BIGINT NOT NULL CHECK (protocol_uid >= 0),
    name         TEXT NOT NULL CHECK (name <> ''),
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (bucket_id, name),
    UNIQUE (bucket_id, protocol_uid)
);

CREATE TABLE IF NOT EXISTS cc_catalog.collections (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    scope_id        BIGINT NOT NULL REFERENCES cc_catalog.scopes(id) ON DELETE CASCADE,
    bucket_id       BIGINT NOT NULL REFERENCES cc_catalog.buckets(id) ON DELETE CASCADE,
    protocol_uid    BIGINT NOT NULL CHECK (protocol_uid >= 0),
    name            TEXT NOT NULL CHECK (name <> ''),
    max_ttl_seconds BIGINT CHECK (max_ttl_seconds IS NULL
                                  OR (max_ttl_seconds >= 0 AND max_ttl_seconds <= 2147483647)),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (scope_id, name),
    UNIQUE (bucket_id, protocol_uid)
);

-- A collection must belong to the bucket that owns its scope. Enforced in the database because
-- a mismatch would silently misroute data, and application-level checks are not enough when a
-- migration or an operator is writing rows.
CREATE OR REPLACE FUNCTION cc_catalog.assert_collection_bucket() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    scope_bucket BIGINT;
BEGIN
    SELECT bucket_id INTO scope_bucket FROM cc_catalog.scopes WHERE id = NEW.scope_id;
    IF scope_bucket IS NULL THEN
        RAISE EXCEPTION 'scope % does not exist', NEW.scope_id;
    END IF;
    IF scope_bucket <> NEW.bucket_id THEN
        RAISE EXCEPTION 'collection bucket % does not match scope bucket %',
            NEW.bucket_id, scope_bucket;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS collections_bucket_check ON cc_catalog.collections;

CREATE TRIGGER collections_bucket_check
    BEFORE INSERT OR UPDATE OF scope_id, bucket_id ON cc_catalog.collections
    FOR EACH ROW EXECUTE FUNCTION cc_catalog.assert_collection_bucket();

-- Default bucket and default scope/collection. Couchbase always exposes `_default`.
INSERT INTO cc_catalog.buckets (name, bucket_type)
VALUES ('default', 'couchbase')
ON CONFLICT (name) DO NOTHING;

INSERT INTO cc_catalog.scopes (bucket_id, protocol_uid, name)
SELECT id, 0, '_default' FROM cc_catalog.buckets WHERE name = 'default'
ON CONFLICT (bucket_id, name) DO NOTHING;

INSERT INTO cc_catalog.collections (scope_id, bucket_id, protocol_uid, name)
SELECT s.id, s.bucket_id, 0, '_default'
FROM cc_catalog.scopes s
JOIN cc_catalog.buckets b ON b.id = s.bucket_id
WHERE b.name = 'default' AND s.name = '_default'
ON CONFLICT (scope_id, name) DO NOTHING;

-- Index catalog: the original SQL++ definition, the normalised form, the generated DDL and the
-- physical identifier are all retained so that index eligibility can be explained and rebuilt.
CREATE TABLE IF NOT EXISTS cc_catalog.index_definitions (
    id                BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    bucket_id         BIGINT NOT NULL REFERENCES cc_catalog.buckets(id) ON DELETE CASCADE,
    scope_id          BIGINT NOT NULL REFERENCES cc_catalog.scopes(id) ON DELETE CASCADE,
    collection_id     BIGINT NOT NULL REFERENCES cc_catalog.collections(id) ON DELETE CASCADE,
    name              TEXT NOT NULL,
    is_primary        BOOLEAN NOT NULL DEFAULT false,
    definition        TEXT NOT NULL,
    normalized        JSONB NOT NULL DEFAULT '{}'::jsonb,
    generated_sql     TEXT NOT NULL,
    physical_name     TEXT,
    state             TEXT NOT NULL DEFAULT 'building'
                      CHECK (state IN ('building', 'online', 'offline', 'failed')),
    compatibility     TEXT NOT NULL DEFAULT 'unknown'
                      CHECK (compatibility IN ('unknown', 'verified', 'unsupported')),
    last_error        TEXT,
    last_validated_at TIMESTAMPTZ,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (collection_id, name)
);

CREATE INDEX IF NOT EXISTS index_definitions_collection_idx
    ON cc_catalog.index_definitions (collection_id);
