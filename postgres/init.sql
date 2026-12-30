CREATE EXTENSION IF NOT EXISTS "pgcrypto";

CREATE TABLE IF NOT EXISTS organization (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_name TEXT UNIQUE NOT NULL,
    description TEXT,
    tags TEXT[],
    creation_date TIMESTAMPTZ DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS project (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id UUID NOT NULL REFERENCES organization(id) ON DELETE CASCADE,
    project_name TEXT NOT NULL,
    description TEXT,
    tags TEXT[],
    creation_date TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (project_name, organization_id)
);

CREATE TABLE IF NOT EXISTS collection (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id UUID NOT NULL REFERENCES organization(id) ON DELETE CASCADE,
    project_id UUID NOT NULL REFERENCES project(id) ON DELETE CASCADE,
    collection_name TEXT NOT NULL,
    description TEXT,
    tags TEXT[],
    creation_date TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (collection_name, project_id)
);

CREATE TABLE IF NOT EXISTS api_keys (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    project_id UUID NOT NULL REFERENCES project(id) ON DELETE CASCADE,
    api_key TEXT NOT NULL,
    key_type TEXT NOT NULL CHECK (key_type IN ('read', 'write', 'master')),
    created_at TIMESTAMPTZ DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_api_keys_hash ON api_keys(api_key);
CREATE INDEX IF NOT EXISTS idx_api_keys_project ON api_keys(project_id);

CREATE TABLE IF NOT EXISTS users (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id UUID NOT NULL REFERENCES organization(id) ON DELETE CASCADE,
    username TEXT UNIQUE NOT NULL,
    password TEXT NOT NULL,
    role TEXT DEFAULT 'member',
    creation_date TIMESTAMPTZ DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS user_projects (
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    project_id UUID NOT NULL REFERENCES project(id) ON DELETE CASCADE,
    PRIMARY KEY (user_id, project_id)
);

CREATE TABLE IF NOT EXISTS revoked_tokens (
    jti TEXT PRIMARY KEY,
    revoked_at TIMESTAMPTZ DEFAULT NOW(),
    expires_at TIMESTAMPTZ
);

CREATE TABLE IF NOT EXISTS flink_jobs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    collection_id UUID,
    project_id UUID,
    session_handle TEXT,
    operation_handle TEXT,
    job_type TEXT,
    config TEXT,
    sink_topic TEXT,
    status TEXT,
    created_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS device (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    project_id UUID NOT NULL REFERENCES project(id) ON DELETE CASCADE,
    organization_id UUID NOT NULL REFERENCES organization(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    description TEXT,
    tags TEXT[],
    status TEXT DEFAULT 'active',
    last_seen TIMESTAMPTZ,
    created_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS device_shadow (
    device_id UUID PRIMARY KEY REFERENCES device(id) ON DELETE CASCADE,
    reported_state TEXT,
    desired_state TEXT,
    reported_at TIMESTAMPTZ,
    desired_at TIMESTAMPTZ
);

CREATE TABLE IF NOT EXISTS rules (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    project_id UUID NOT NULL REFERENCES project(id) ON DELETE CASCADE,
    collection_id UUID NOT NULL REFERENCES collection(id) ON DELETE CASCADE,
    name TEXT,
    description TEXT,
    field TEXT NOT NULL,
    operator TEXT NOT NULL,
    threshold DOUBLE PRECISION,
    webhook_url TEXT NOT NULL,
    cooldown_seconds INT DEFAULT 0,
    last_fired_at TIMESTAMPTZ,
    enabled BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMPTZ DEFAULT NOW()
);

-- Scoped API keys: organization/project scopes, audit, authorization functions
-- Fully idempotent: safe to run any number of times (fresh volume init, manual psql, restored dumps).

-- api_keys: legacy rows keep project_id; scoped rows have project_id NULL
ALTER TABLE api_keys ALTER COLUMN project_id DROP NOT NULL;
ALTER TABLE api_keys ADD COLUMN IF NOT EXISTS name TEXT;
ALTER TABLE api_keys ADD COLUMN IF NOT EXISTS organization_id UUID REFERENCES organization(id) ON DELETE CASCADE;
ALTER TABLE api_keys ADD COLUMN IF NOT EXISTS created_by UUID REFERENCES users(id) ON DELETE SET NULL;
ALTER TABLE api_keys ADD COLUMN IF NOT EXISTS last_used_at TIMESTAMPTZ;
ALTER TABLE api_keys ADD COLUMN IF NOT EXISTS expires_at TIMESTAMPTZ;
ALTER TABLE api_keys ADD COLUMN IF NOT EXISTS revoked_at TIMESTAMPTZ;

-- Backfill only unnamed rows, then default so legacy writers that omit name keep working.
UPDATE api_keys SET name = 'legacy-' || key_type || '-' || left(id::text, 8)
WHERE name IS NULL OR name = '';
ALTER TABLE api_keys ALTER COLUMN name SET DEFAULT 'unnamed-key';
ALTER TABLE api_keys ALTER COLUMN name SET NOT NULL;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM api_keys GROUP BY api_key HAVING count(*) > 1) THEN
        RAISE EXCEPTION 'duplicate api_keys.api_key hashes exist; rotate duplicates before applying the schema';
    END IF;
END $$;
CREATE UNIQUE INDEX IF NOT EXISTS uq_api_keys_hash ON api_keys(api_key);

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'ck_api_keys_shape' AND conrelid = 'api_keys'::regclass
    ) THEN
        ALTER TABLE api_keys ADD CONSTRAINT ck_api_keys_shape CHECK (
               (project_id IS NOT NULL AND organization_id IS NULL)
            OR (project_id IS NULL AND key_type = 'master' AND organization_id IS NULL)
            OR (project_id IS NULL AND key_type IN ('read', 'write') AND organization_id IS NOT NULL)
        );
    END IF;
END $$;

CREATE TABLE IF NOT EXISTS api_key_organizations (
    api_key_id UUID REFERENCES api_keys(id) ON DELETE CASCADE,
    organization_id UUID REFERENCES organization(id) ON DELETE CASCADE,
    granted_at TIMESTAMPTZ DEFAULT NOW(),
    PRIMARY KEY (api_key_id, organization_id)
);

CREATE TABLE IF NOT EXISTS api_key_projects (
    api_key_id UUID REFERENCES api_keys(id) ON DELETE CASCADE,
    project_id UUID REFERENCES project(id) ON DELETE CASCADE,
    granted_at TIMESTAMPTZ DEFAULT NOW(),
    PRIMARY KEY (api_key_id, project_id)
);

CREATE OR REPLACE FUNCTION api_key_projects_check() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM api_keys k JOIN project p ON p.id = NEW.project_id
        WHERE k.id = NEW.api_key_id
          AND k.project_id IS NULL
          AND k.key_type IN ('read', 'write')
          AND k.organization_id = p.organization_id
    ) THEN
        RAISE EXCEPTION 'project % not in key organization or key is not a scoped read/write key',
            NEW.project_id;
    END IF;
    RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_api_key_projects_same_org ON api_key_projects;
CREATE TRIGGER trg_api_key_projects_same_org BEFORE INSERT OR UPDATE ON api_key_projects
    FOR EACH ROW EXECUTE FUNCTION api_key_projects_check();

CREATE OR REPLACE FUNCTION api_key_organizations_check() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM api_keys k
        WHERE k.id = NEW.api_key_id AND k.project_id IS NULL AND k.key_type = 'master'
    ) THEN
        RAISE EXCEPTION 'organization grants only allowed on scoped master keys';
    END IF;
    RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_api_key_organizations_master ON api_key_organizations;
CREATE TRIGGER trg_api_key_organizations_master BEFORE INSERT OR UPDATE ON api_key_organizations
    FOR EACH ROW EXECUTE FUNCTION api_key_organizations_check();

-- No FK on api_key_id: audit rows survive a hard delete of the key.
CREATE TABLE IF NOT EXISTS api_key_audit (
    id BIGSERIAL PRIMARY KEY,
    api_key_id UUID,
    action TEXT NOT NULL CHECK (action IN (
        'create', 'grant_add', 'grant_remove', 'grants_set', 'regenerate',
        'revoke', 'delete', 'convert', 'rename', 'expiry_set'
    )),
    actor_user_id UUID,
    details JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- actor_key_id: key that performed an audited action when a scoped master key acted
-- (actor_user_id is NULL then). Intentionally no FK: audit rows outlive deleted keys.
ALTER TABLE api_key_audit ADD COLUMN IF NOT EXISTS actor_key_id UUID NULL;
CREATE INDEX IF NOT EXISTS idx_api_key_audit_actor_key ON api_key_audit(actor_key_id);

-- Single authorization source for API, MQTT and CoAP: no row means denied.
CREATE OR REPLACE FUNCTION cenotoo_key_authorize(p_hash TEXT, p_project UUID)
RETURNS TABLE (key_id UUID, key_type TEXT, scope TEXT, organization_id UUID)
LANGUAGE sql STABLE AS $$
    SELECT k.id, k.key_type,
           CASE WHEN k.project_id IS NOT NULL THEN 'legacy' ELSE 'scoped' END,
           p.organization_id
    FROM api_keys k JOIN project p ON p.id = p_project
    WHERE k.api_key = p_hash
      AND k.revoked_at IS NULL
      AND (k.expires_at IS NULL OR k.expires_at > now())
      AND (   k.project_id = p_project
           OR (k.key_type = 'master' AND k.project_id IS NULL AND EXISTS (
                  SELECT 1 FROM api_key_organizations g
                  WHERE g.api_key_id = k.id AND g.organization_id = p.organization_id))
           OR (k.key_type IN ('read', 'write') AND k.organization_id = p.organization_id
               AND EXISTS (
                  SELECT 1 FROM api_key_projects g
                  WHERE g.api_key_id = k.id AND g.project_id = p_project)));
$$;

-- Companion for project-less endpoints: the organizations a live key reaches.
CREATE OR REPLACE FUNCTION cenotoo_key_principal(p_hash TEXT)
RETURNS TABLE (key_id UUID, key_type TEXT, scope TEXT, org_ids UUID[])
LANGUAGE sql STABLE AS $$
    SELECT k.id, k.key_type,
           CASE WHEN k.project_id IS NOT NULL THEN 'legacy' ELSE 'scoped' END,
           CASE
               WHEN k.project_id IS NOT NULL THEN
                   ARRAY(SELECT p.organization_id FROM project p WHERE p.id = k.project_id)
               WHEN k.key_type = 'master' THEN
                   ARRAY(SELECT g.organization_id FROM api_key_organizations g
                         WHERE g.api_key_id = k.id ORDER BY g.organization_id)
               ELSE ARRAY[k.organization_id]
           END
    FROM api_keys k
    WHERE k.api_key = p_hash
      AND k.revoked_at IS NULL
      AND (k.expires_at IS NULL OR k.expires_at > now());
$$;
