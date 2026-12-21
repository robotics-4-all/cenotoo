"""Integration tests for postgres/migrate.py against a real PostgreSQL server."""
# pylint: disable=missing-function-docstring,redefined-outer-name

import re
import subprocess
import sys
from pathlib import Path

POSTGRES_DIR = Path(__file__).resolve().parents[1]
MIGRATE_PY = POSTGRES_DIR / "migrate.py"
INIT_SQL = POSTGRES_DIR / "init.sql"
MIGRATION_VERSIONS = sorted(path.stem for path in (POSTGRES_DIR / "migrations").glob("*.sql"))

BASELINE_TABLES = {
    "organization",
    "project",
    "collection",
    "api_keys",
    "users",
    "user_projects",
    "revoked_tokens",
    "flink_jobs",
    "device",
    "device_shadow",
    "rules",
}


def applied_versions(query):
    return [row[0] for row in query("SELECT version FROM schema_migrations ORDER BY version")]


def public_tables(query):
    rows = query("SELECT tablename FROM pg_tables WHERE schemaname = 'public'")
    return {row[0] for row in rows}


def legacy_init_sql_without_user_projects():
    sql = INIT_SQL.read_text()
    stripped = re.sub(r"CREATE TABLE IF NOT EXISTS user_projects \(.*?\n\);\n", "", sql, flags=re.S)
    assert stripped != sql
    return stripped


def test_empty_database_gets_baseline(migrate, query):
    result = migrate()

    assert result.returncode == 0, result.stderr
    assert applied_versions(query) == MIGRATION_VERSIONS
    assert public_tables(query) >= BASELINE_TABLES


def test_second_run_is_a_noop(migrate, query):
    assert migrate().returncode == 0
    checksums_before = query("SELECT version, checksum, applied_at FROM schema_migrations")

    result = migrate()

    assert result.returncode == 0, result.stderr
    assert "0 pending" in result.stdout
    assert query("SELECT version, checksum, applied_at FROM schema_migrations") == checksums_before


def test_legacy_database_missing_user_projects_is_repaired(migrate, query, run_sql):
    run_sql(legacy_init_sql_without_user_projects())
    run_sql(
        "INSERT INTO organization (organization_name) VALUES ('acme');"
        "INSERT INTO project (organization_id, project_name) "
        "SELECT id, 'p1' FROM organization;"
    )
    assert "user_projects" not in public_tables(query)

    result = migrate()

    assert result.returncode == 0, result.stderr
    assert "user_projects" in public_tables(query)
    assert applied_versions(query) == MIGRATION_VERSIONS
    assert query("SELECT project_name FROM project") == [("p1",)]


def test_checksum_mismatch_on_applied_file_exits_2(migrate, migrations_copy, query):
    assert migrate(migrations_dir=migrations_copy).returncode == 0
    baseline = migrations_copy / "0001_baseline.sql"
    baseline.write_text(baseline.read_text() + "\n")
    (migrations_copy / "0002_after.sql").write_text("CREATE TABLE after_mismatch (id INT);\n")

    result = migrate(migrations_dir=migrations_copy)

    assert result.returncode == 2
    assert "checksum mismatch" in result.stderr
    assert "0001_baseline" in result.stderr
    assert "after_mismatch" not in public_tables(query)


def test_concurrent_runs_apply_each_migration_once(migrate_env, migrations_copy, query):
    (migrations_copy / "9999_slow.sql").write_text(
        "SELECT pg_sleep(2);\nCREATE TABLE slow_marker (id INT);\n"
    )
    cmd = [sys.executable, str(MIGRATE_PY), "--dir", str(migrations_copy)]

    runs = [
        subprocess.Popen(
            cmd, env=migrate_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
        )
        for _ in range(2)
    ]
    outputs = [run.communicate(timeout=120) for run in runs]

    assert [run.returncode for run in runs] == [0, 0], outputs
    assert applied_versions(query) == [*MIGRATION_VERSIONS, "9999_slow"]
    stdouts = [stdout for stdout, _ in outputs]
    assert sum("applied 9999_slow" in out for out in stdouts) == 1, stdouts
    assert sum("0 pending" in out for out in stdouts) == 1, stdouts


def test_failing_migration_rolls_back_and_exits_1(migrate, migrations_copy, query):
    (migrations_copy / "0002_broken.sql").write_text(
        "CREATE TABLE half_done (id INT);\nSELECT * FROM table_that_does_not_exist;\n"
    )

    result = migrate(migrations_dir=migrations_copy)

    assert result.returncode == 1
    assert "0002_broken" in result.stderr
    assert "half_done" not in public_tables(query)
    assert applied_versions(query) == ["0001_baseline"]


def test_database_initialised_by_init_sql_is_recorded_then_upgraded(
    migrate, migrations_copy, query, run_sql
):
    run_sql(INIT_SQL.read_text())
    (migrations_copy / "9999_next.sql").write_text("CREATE TABLE next_marker (id INT);\n")

    result = migrate(migrations_dir=migrations_copy)

    assert result.returncode == 0, result.stderr
    assert applied_versions(query) == [*MIGRATION_VERSIONS, "9999_next"]
    assert "next_marker" in public_tables(query)
