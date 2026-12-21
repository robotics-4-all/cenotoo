-- 0002: scoped API keys (org/project grants) and the shared authorization functions.
-- Fully idempotent: safe to run any number of times (runner re-run, manual psql, restored dumps).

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
        RAISE EXCEPTION '0002: duplicate api_keys.api_key hashes exist; rotate duplicates before migrating';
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
