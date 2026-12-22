"""Fixtures for the PostgreSQL migration tests.

The tests need a real PostgreSQL server. Point them at an existing one with
MIGRATE_TEST_PG_HOST / MIGRATE_TEST_PG_PORT / MIGRATE_TEST_PG_USER /
MIGRATE_TEST_PG_PASSWORD, otherwise a throwaway postgres:16-alpine container
is started for the session and removed afterwards.
"""
# pylint: disable=missing-function-docstring,redefined-outer-name

import os
import shutil
import subprocess
import sys
import time
import uuid
from pathlib import Path

import pytest

psycopg2 = pytest.importorskip("psycopg2")

POSTGRES_DIR = Path(__file__).resolve().parents[1]
MIGRATE_PY = POSTGRES_DIR / "migrate.py"
MIGRATIONS_DIR = POSTGRES_DIR / "migrations"
INIT_SQL = POSTGRES_DIR / "init.sql"
TEST_IMAGE = "postgres:16-alpine"


def _wait_until_ready(server, timeout=60):
    deadline = time.time() + timeout
    while True:
        try:
            psycopg2.connect(dbname="postgres", **server).close()
            return
        except psycopg2.OperationalError:
            if time.time() > deadline:
                raise
            time.sleep(0.5)


@pytest.fixture(scope="session")
def pg_server():
    if os.environ.get("MIGRATE_TEST_PG_HOST"):
        server = {
            "host": os.environ["MIGRATE_TEST_PG_HOST"],
            "port": int(os.environ.get("MIGRATE_TEST_PG_PORT", "5432")),
            "user": os.environ.get("MIGRATE_TEST_PG_USER", "postgres"),
            "password": os.environ.get("MIGRATE_TEST_PG_PASSWORD", ""),
        }
        _wait_until_ready(server)
        yield server
        return

    if shutil.which("docker") is None:
        pytest.skip("docker not available and MIGRATE_TEST_PG_HOST not set")

    name = f"cenotoo-migrate-test-{uuid.uuid4().hex[:8]}"
    subprocess.run(
        [
            "docker",
            "run",
            "-d",
            "--rm",
            "--name",
            name,
            "-e",
            "POSTGRES_PASSWORD=test",
            "-p",
            "127.0.0.1::5432",
            TEST_IMAGE,
        ],
        check=True,
        capture_output=True,
    )
    try:
        mapping = subprocess.run(
            ["docker", "port", name, "5432/tcp"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.splitlines()[0]
        server = {
            "host": "127.0.0.1",
            "port": int(mapping.rsplit(":", 1)[1]),
            "user": "postgres",
            "password": "test",
        }
        _wait_until_ready(server)
        yield server
    finally:
        subprocess.run(["docker", "rm", "-f", name], capture_output=True, check=False)


@pytest.fixture
def db(pg_server):
    dbname = f"t_{uuid.uuid4().hex[:12]}"
    admin = psycopg2.connect(dbname="postgres", **pg_server)
    admin.autocommit = True
    with admin.cursor() as cur:
        cur.execute(f'CREATE DATABASE "{dbname}"')
    params = dict(pg_server, dbname=dbname)
    yield params
    with admin.cursor() as cur:
        cur.execute(f'DROP DATABASE IF EXISTS "{dbname}" WITH (FORCE)')
    admin.close()


@pytest.fixture
def run_sql(db):
    def _run(sql):
        conn = psycopg2.connect(**db)
        try:
            with conn, conn.cursor() as cur:
                cur.execute(sql)
        finally:
            conn.close()

    return _run


@pytest.fixture
def query(db):
    def _query(sql, params=None):
        conn = psycopg2.connect(**db)
        try:
            with conn.cursor() as cur:
                cur.execute(sql, params)
                return cur.fetchall()
        finally:
            conn.close()

    return _query


@pytest.fixture
def migrate_env(db):
    env = dict(os.environ)
    env.update(
        POSTGRES_HOST=db["host"],
        POSTGRES_PORT=str(db["port"]),
        POSTGRES_DB=db["dbname"],
        POSTGRES_USER=db["user"],
        POSTGRES_PASSWORD=db["password"],
    )
    return env


@pytest.fixture
def migrate(migrate_env):
    def _migrate(*args, migrations_dir=None):
        cmd = [sys.executable, str(MIGRATE_PY), *args]
        if migrations_dir is not None:
            cmd += ["--dir", str(migrations_dir)]
        return subprocess.run(
            cmd, env=migrate_env, capture_output=True, text=True, timeout=120, check=False
        )

    return _migrate


@pytest.fixture
def migrations_copy(tmp_path):
    target = tmp_path / "migrations"
    shutil.copytree(MIGRATIONS_DIR, target)
    return target
