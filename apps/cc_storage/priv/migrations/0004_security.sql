-- 0004_security.sql
-- Users, verifiers, grants and the audit trail.

CREATE TABLE IF NOT EXISTS cc_security.users (
    id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    username            TEXT NOT NULL UNIQUE CHECK (username <> '' AND length(username) <= 128),
    display_name        TEXT,
    -- PBKDF2-HMAC-SHA-256 verifier for PLAIN authentication:
    --   pbkdf2-sha256$<iterations>$<salt-b64>$<hash-b64>
    password_verifier   TEXT,
    -- SCRAM verifiers store the salted password, StoredKey and ServerKey:
    --   <iterations>$<salt-b64>$<stored-key-b64>$<server-key-b64>
    scram_sha256_verifier TEXT,
    scram_sha512_verifier TEXT,
    roles               TEXT[] NOT NULL DEFAULT '{}',
    disabled            BOOLEAN NOT NULL DEFAULT false,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    last_login_at       TIMESTAMPTZ,
    failed_login_count  INTEGER NOT NULL DEFAULT 0 CHECK (failed_login_count >= 0)
);

-- Resource-scoped roles. A grant without a resource applies at cluster level. Bucket, scope and
-- collection identifiers are stored as names so that a grant survives re-creation of a
-- collection with the same name (Couchbase has the same behaviour).
CREATE TABLE IF NOT EXISTS cc_security.grants (
    id          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id     BIGINT NOT NULL REFERENCES cc_security.users(id) ON DELETE CASCADE,
    role        TEXT NOT NULL CHECK (role IN (
                    'data_reader', 'data_writer', 'data_dcp_reader',
                    'query_select', 'query_insert', 'query_update', 'query_delete',
                    'query_manage_index', 'query_system_catalog',
                    'bucket_admin', 'scope_admin', 'collection_admin',
                    'cluster_admin', 'read_only_admin', 'security_admin',
                    'migration_admin', 'replication_admin'
                )),
    bucket      TEXT,
    scope       TEXT,
    collection  TEXT,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE NULLS NOT DISTINCT (user_id, role, bucket, scope, collection)
);

CREATE INDEX IF NOT EXISTS grants_user_idx ON cc_security.grants (user_id);

CREATE TABLE IF NOT EXISTS cc_security.audit_log (
    id          BIGSERIAL PRIMARY KEY,
    at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    actor       TEXT,
    action      TEXT NOT NULL,
    outcome     TEXT NOT NULL CHECK (outcome IN ('allowed', 'denied', 'failed')),
    resource    TEXT,
    remote      TEXT,
    detail      JSONB NOT NULL DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS audit_log_at_idx ON cc_security.audit_log (at DESC);
CREATE INDEX IF NOT EXISTS audit_log_actor_idx ON cc_security.audit_log (actor, at DESC);
