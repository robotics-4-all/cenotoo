"""Integration tests for migration 0002: scoped API keys and cenotoo_key_authorize."""
# pylint: disable=missing-function-docstring,redefined-outer-name

import hashlib
import re
from pathlib import Path

import psycopg2
import pytest

POSTGRES_DIR = Path(__file__).resolve().parents[1]
BASELINE_SQL = POSTGRES_DIR / "migrations" / "0001_baseline.sql"
SCOPED_SQL = POSTGRES_DIR / "migrations" / "0002_scoped_api_keys.sql"
INIT_SQL = POSTGRES_DIR / "init.sql"


def key_hash(secret):
    return hashlib.sha256(secret.encode()).hexdigest()


@pytest.fixture
def sql(db):
    def _sql(statement, params=None):
        conn = psycopg2.connect(**db)
        try:
            with conn, conn.cursor() as cur:
                cur.execute(statement, params)
                return cur.fetchall() if cur.description else []
        finally:
            conn.close()

    return _sql


@pytest.fixture
def baseline(run_sql):
    run_sql(BASELINE_SQL.read_text())


@pytest.fixture
def scoped(baseline, run_sql):
    del baseline  # dependency only: schema must be at baseline first
    run_sql(SCOPED_SQL.read_text())


@pytest.fixture
def world(scoped, sql):
    del scoped  # dependency only: scoped-keys migration must be applied

    def org(name):
        return sql(
            "INSERT INTO organization (organization_name) VALUES (%s) RETURNING id", (name,)
        )[0][0]

    def project(org_id, name):
        return sql(
            "INSERT INTO project (organization_id, project_name) VALUES (%s, %s) RETURNING id",
            (org_id, name),
        )[0][0]

    org_a, org_b = org("acme"), org("globex")
    return {
        "org_a": org_a,
        "org_b": org_b,
        "a1": project(org_a, "a1"),
        "a2": project(org_a, "a2"),
        "b1": project(org_b, "b1"),
    }


@pytest.fixture
def add_key(sql):
    def _add_key(secret, key_type, project_id=None, organization_id=None, **extra):
        columns = ["api_key", "key_type", "project_id", "organization_id", *extra]
        values = [key_hash(secret), key_type, project_id, organization_id, *extra.values()]
        placeholders = ", ".join(["%s"] * len(values))
        return sql(
            f"INSERT INTO api_keys ({', '.join(columns)}) VALUES ({placeholders}) RETURNING id",
            values,
        )[0][0]

    return _add_key


@pytest.fixture
def authorize(sql):
    def _authorize(secret, project_id):
        return sql(
            "SELECT key_id, key_type, scope, organization_id FROM cenotoo_key_authorize(%s, %s)",
            (key_hash(secret), project_id),
        )

    return _authorize


@pytest.fixture
def principal(sql):
    def _principal(secret):
        return sql(
            "SELECT key_id, key_type, scope, org_ids::text[] FROM cenotoo_key_principal(%s)",
            (key_hash(secret),),
        )

    return _principal


def test_legacy_key_authorizes_only_its_own_project(world, add_key, authorize):
    key_id = add_key("legacy", "write", project_id=world["a1"])

    assert authorize("legacy", world["a1"]) == [(key_id, "write", "legacy", world["org_a"])]
    assert authorize("legacy", world["a2"]) == []
    assert authorize("legacy", world["b1"]) == []


def test_scoped_master_authorizes_any_project_in_granted_org(world, add_key, authorize, sql):
    key_id = add_key("master", "master")
    sql(
        "INSERT INTO api_key_organizations (api_key_id, organization_id) VALUES (%s, %s)",
        (key_id, world["org_a"]),
    )

    assert authorize("master", world["a1"]) == [(key_id, "master", "scoped", world["org_a"])]
    assert authorize("master", world["a2"]) == [(key_id, "master", "scoped", world["org_a"])]
    assert authorize("master", world["b1"]) == []


def test_scoped_master_without_grants_authorizes_nothing(world, add_key, authorize):
    add_key("master", "master")

    assert authorize("master", world["a1"]) == []


@pytest.mark.parametrize("key_type", ["read", "write"])
def test_scoped_read_write_authorizes_only_granted_projects(
    world, add_key, authorize, sql, key_type
):
    key_id = add_key("rw", key_type, organization_id=world["org_a"])
    sql(
        "INSERT INTO api_key_projects (api_key_id, project_id) VALUES (%s, %s)",
        (key_id, world["a1"]),
    )

    assert authorize("rw", world["a1"]) == [(key_id, key_type, "scoped", world["org_a"])]
    assert authorize("rw", world["a2"]) == []
    assert authorize("rw", world["b1"]) == []


def test_unknown_hash_or_project_returns_no_row(world, add_key, authorize):
    add_key("legacy", "read", project_id=world["a1"])

    assert authorize("other-secret", world["a1"]) == []
    assert authorize("legacy", "00000000-0000-0000-0000-000000000000") == []


def test_revoked_key_returns_no_row(world, add_key, authorize, sql):
    key_id = add_key("legacy", "read", project_id=world["a1"])
    sql("UPDATE api_keys SET revoked_at = now() WHERE id = %s", (key_id,))

    assert authorize("legacy", world["a1"]) == []


def test_expired_key_returns_no_row(world, add_key, authorize, sql):
    key_id = add_key("legacy", "read", project_id=world["a1"])
    sql("UPDATE api_keys SET expires_at = now() + interval '1 hour' WHERE id = %s", (key_id,))
    assert len(authorize("legacy", world["a1"])) == 1

    sql("UPDATE api_keys SET expires_at = now() - interval '1 second' WHERE id = %s", (key_id,))
    assert authorize("legacy", world["a1"]) == []


def test_removed_org_grant_denies_immediately(world, add_key, authorize, sql):
    key_id = add_key("master", "master")
    sql(
        "INSERT INTO api_key_organizations (api_key_id, organization_id) VALUES (%s, %s)",
        (key_id, world["org_a"]),
    )
    assert len(authorize("master", world["a1"])) == 1

    sql("DELETE FROM api_key_organizations WHERE api_key_id = %s", (key_id,))
    assert authorize("master", world["a1"]) == []


def test_removed_project_grant_denies_immediately(world, add_key, authorize, sql):
    key_id = add_key("rw", "read", organization_id=world["org_a"])
    sql(
        "INSERT INTO api_key_projects (api_key_id, project_id) VALUES (%s, %s)",
        (key_id, world["a1"]),
    )
    assert len(authorize("rw", world["a1"])) == 1

    sql("DELETE FROM api_key_projects WHERE api_key_id = %s", (key_id,))
    assert authorize("rw", world["a1"]) == []


def test_principal_of_scoped_master_lists_granted_orgs(world, add_key, principal, sql):
    key_id = add_key("master", "master")
    for org_id in (world["org_a"], world["org_b"]):
        sql(
            "INSERT INTO api_key_organizations (api_key_id, organization_id) VALUES (%s, %s)",
            (key_id, org_id),
        )

    [(found_id, key_type, scope, org_ids)] = principal("master")

    assert (found_id, key_type, scope) == (key_id, "master", "scoped")
    assert sorted(org_ids) == sorted([world["org_a"], world["org_b"]])


def test_principal_of_scoped_read_write_is_its_org(world, add_key, principal):
    key_id = add_key("rw", "write", organization_id=world["org_b"])

    assert principal("rw") == [(key_id, "write", "scoped", [world["org_b"]])]


def test_principal_of_legacy_key_is_its_project_org(world, add_key, principal):
    key_id = add_key("legacy", "master", project_id=world["a2"])

    assert principal("legacy") == [(key_id, "master", "legacy", [world["org_a"]])]


def test_principal_of_revoked_or_expired_key_is_empty(world, add_key, principal, sql):
    revoked = add_key("revoked", "read", project_id=world["a1"])
    expired = add_key("expired", "read", project_id=world["a1"])
    sql("UPDATE api_keys SET revoked_at = now() WHERE id = %s", (revoked,))
    sql("UPDATE api_keys SET expires_at = now() - interval '1 minute' WHERE id = %s", (expired,))

    assert principal("revoked") == []
    assert principal("expired") == []


def test_project_grant_from_other_org_is_rejected(world, add_key, sql):
    key_id = add_key("rw", "read", organization_id=world["org_a"])

    with pytest.raises(psycopg2.Error, match="not in key organization"):
        sql(
            "INSERT INTO api_key_projects (api_key_id, project_id) VALUES (%s, %s)",
            (key_id, world["b1"]),
        )


@pytest.mark.parametrize("kind", ["scoped-master", "legacy"])
def test_project_grant_on_non_read_write_key_is_rejected(world, add_key, sql, kind):
    if kind == "scoped-master":
        key_id = add_key("k", "master")
    else:
        key_id = add_key("k", "read", project_id=world["a1"])

    with pytest.raises(psycopg2.Error, match="not a scoped read/write key"):
        sql(
            "INSERT INTO api_key_projects (api_key_id, project_id) VALUES (%s, %s)",
            (key_id, world["a2"]),
        )


@pytest.mark.parametrize("kind", ["scoped-read", "scoped-write", "legacy-master"])
def test_org_grant_on_non_scoped_master_key_is_rejected(world, add_key, sql, kind):
    if kind == "legacy-master":
        key_id = add_key("k", "master", project_id=world["a1"])
    else:
        key_id = add_key("k", kind.split("-")[1], organization_id=world["org_a"])

    with pytest.raises(psycopg2.Error, match="only allowed on scoped master keys"):
        sql(
            "INSERT INTO api_key_organizations (api_key_id, organization_id) VALUES (%s, %s)",
            (key_id, world["org_a"]),
        )


@pytest.mark.parametrize(
    ("key_type", "use_project", "use_org"),
    [
        ("read", True, True),
        ("master", False, True),
        ("read", False, False),
        ("write", False, False),
    ],
)
def test_shape_check_rejects_invalid_combinations(world, add_key, key_type, use_project, use_org):
    with pytest.raises(psycopg2.errors.CheckViolation, match="ck_api_keys_shape"):
        add_key(
            "bad",
            key_type,
            project_id=world["a1"] if use_project else None,
            organization_id=world["org_a"] if use_org else None,
        )


def test_hash_is_unique(world, add_key):
    add_key("same", "read", project_id=world["a1"])

    with pytest.raises(psycopg2.errors.UniqueViolation):
        add_key("same", "write", project_id=world["a2"])


@pytest.mark.usefixtures("baseline")
def test_existing_rows_get_name_backfilled(run_sql, sql):
    sql("INSERT INTO organization (organization_name) VALUES ('acme')")
    sql("INSERT INTO project (organization_id, project_name) SELECT id, 'p1' FROM organization")
    key_id = sql(
        "INSERT INTO api_keys (project_id, api_key, key_type) "
        "SELECT id, 'h1', 'read' FROM project RETURNING id"
    )[0][0]

    run_sql(SCOPED_SQL.read_text())

    assert sql("SELECT name FROM api_keys WHERE id = %s", (key_id,)) == [
        (f"legacy-read-{str(key_id)[:8]}",)
    ]


def test_insert_without_name_defaults_to_unnamed_key(world, sql):
    # Legacy writer shape (import_backup.py, old API images): no name column.
    sql(
        "INSERT INTO api_keys (project_id, api_key, key_type) VALUES (%s, %s, 'read')",
        (world["a1"], key_hash("x")),
    )

    assert sql("SELECT name FROM api_keys") == [("unnamed-key",)]


@pytest.mark.usefixtures("baseline")
def test_duplicate_hashes_abort_with_clear_error(run_sql, sql):
    sql("INSERT INTO organization (organization_name) VALUES ('acme')")
    sql("INSERT INTO project (organization_id, project_name) SELECT id, 'p1' FROM organization")
    sql(
        "INSERT INTO api_keys (project_id, api_key, key_type) "
        "SELECT id, 'dup', t FROM project, unnest(ARRAY['read', 'write']) AS t"
    )

    with pytest.raises(psycopg2.Error, match="duplicate api_keys.api_key hashes"):
        run_sql(SCOPED_SQL.read_text())

    columns = sql(
        "SELECT column_name FROM information_schema.columns WHERE table_name = 'api_keys'"
    )
    assert ("name",) not in columns


def test_last_used_at_throttle_updates_once_per_minute(world, add_key, sql):
    key_id = add_key("legacy", "read", project_id=world["a1"])
    throttle = (
        "UPDATE api_keys SET last_used_at = now() WHERE id = %s "
        "AND (last_used_at IS NULL OR last_used_at < now() - interval '60 seconds') "
        "RETURNING id"
    )

    assert sql(throttle, (key_id,)) == [(key_id,)]
    assert sql(throttle, (key_id,)) == []


@pytest.mark.usefixtures("scoped")
def test_audit_table_accepts_known_actions_only(sql):
    sql("INSERT INTO api_key_audit (api_key_id, action) VALUES (gen_random_uuid(), 'create')")

    with pytest.raises(psycopg2.errors.CheckViolation):
        sql("INSERT INTO api_key_audit (action) VALUES ('teleport')")


def test_applying_0002_twice_is_a_noop(world, add_key, run_sql, sql):
    key_id = add_key("legacy", "read", project_id=world["a1"], name="my-key")

    run_sql(SCOPED_SQL.read_text())

    assert sql("SELECT name FROM api_keys WHERE id = %s", (key_id,)) == [("my-key",)]
    assert sql("SELECT count(*) FROM pg_constraint WHERE conname = 'ck_api_keys_shape'") == [(1,)]
    assert sql("SELECT count(*) FROM pg_trigger WHERE tgname LIKE 'trg_api_key_%'") == [(2,)]
    assert sql("SELECT count(*) FROM pg_indexes WHERE indexname = 'uq_api_keys_hash'") == [(1,)]


def test_legacy_db_without_user_projects_upgrades_through_runner(migrate, run_sql, query):
    legacy = re.sub(
        r"CREATE TABLE IF NOT EXISTS user_projects \(.*?\n\);\n",
        "",
        INIT_SQL.read_text(),
        flags=re.S,
    )
    run_sql(legacy)
    run_sql(
        "INSERT INTO organization (organization_name) VALUES ('acme');"
        "INSERT INTO project (organization_id, project_name) SELECT id, 'p1' FROM organization;"
        "INSERT INTO api_keys (project_id, api_key, key_type) "
        "SELECT id, 'h', 'master' FROM project;"
    )

    result = migrate()

    assert result.returncode == 0, result.stderr
    versions = [row[0] for row in query("SELECT version FROM schema_migrations ORDER BY version")]
    assert versions == ["0001_baseline", "0002_scoped_api_keys"]
    tables = {row[0] for row in query("SELECT tablename FROM pg_tables WHERE schemaname='public'")}
    assert {"user_projects", "api_key_organizations", "api_key_projects", "api_key_audit"} <= tables
    assert query("SELECT name FROM api_keys")[0][0].startswith("legacy-master-")
