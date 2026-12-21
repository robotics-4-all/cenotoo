"""Fixtures for the coap-bridge integration tests.

The tests need a real PostgreSQL server with the Cenotoo schema migrations applied.
Point them at an existing one with COAP_BRIDGE_TEST_PG_HOST / COAP_BRIDGE_TEST_PG_PORT /
COAP_BRIDGE_TEST_PG_USER / COAP_BRIDGE_TEST_PG_PASSWORD, otherwise a throwaway
postgres:16-alpine container is started for the session and removed afterwards.
"""
# pylint: disable=missing-function-docstring,redefined-outer-name

import hashlib
import importlib.util
import os
import shutil
import subprocess
import time
import uuid
from pathlib import Path

import pytest

psycopg2 = pytest.importorskip("psycopg2")

COAP_BRIDGE_DIR = Path(__file__).resolve().parents[1]
MIGRATIONS_DIR = COAP_BRIDGE_DIR.parent / "postgres" / "migrations"
MIGRATIONS = ("0001_baseline.sql", "0002_scoped_api_keys.sql")
TEST_IMAGE = "postgres:16-alpine"


def key_hash(secret):
    return hashlib.sha256(secret.encode()).hexdigest()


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
    if os.environ.get("COAP_BRIDGE_TEST_PG_HOST"):
        server = {
            "host": os.environ["COAP_BRIDGE_TEST_PG_HOST"],
            "port": int(os.environ.get("COAP_BRIDGE_TEST_PG_PORT", "5432")),
            "user": os.environ.get("COAP_BRIDGE_TEST_PG_USER", "postgres"),
            "password": os.environ.get("COAP_BRIDGE_TEST_PG_PASSWORD", ""),
        }
        _wait_until_ready(server)
        yield server
        return

    if shutil.which("docker") is None:
        pytest.skip("docker not available and COAP_BRIDGE_TEST_PG_HOST not set")

    name = f"cenotoo-coap-bridge-test-{uuid.uuid4().hex[:8]}"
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
    conn = psycopg2.connect(**params)
    try:
        with conn, conn.cursor() as cur:
            for migration in MIGRATIONS:
                cur.execute((MIGRATIONS_DIR / migration).read_text())
    finally:
        conn.close()
    yield params
    with admin.cursor() as cur:
        cur.execute(f'DROP DATABASE IF EXISTS "{dbname}" WITH (FORCE)')
    admin.close()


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
def coap_bridge(db, monkeypatch):
    spec = importlib.util.spec_from_file_location(
        f"coap_bridge_{uuid.uuid4().hex[:8]}", COAP_BRIDGE_DIR / "coap_bridge.py"
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    monkeypatch.setattr(module, "POSTGRES_HOST", db["host"])
    monkeypatch.setattr(module, "POSTGRES_PORT", db["port"])
    monkeypatch.setattr(module, "POSTGRES_DB", db["dbname"])
    monkeypatch.setattr(module, "POSTGRES_USER", db["user"])
    monkeypatch.setattr(module, "POSTGRES_PASSWORD", db["password"])
    module._connect_postgres()  # pylint: disable=protected-access
    yield module
    module._pg_conn.close()  # pylint: disable=protected-access


@pytest.fixture
def world(sql):
    def org(name):
        return sql(
            "INSERT INTO organization (organization_name) VALUES (%s) RETURNING id", (name,)
        )[0][0]

    def project(org_id, name):
        project_id = sql(
            "INSERT INTO project (organization_id, project_name) VALUES (%s, %s) RETURNING id",
            (org_id, name),
        )[0][0]
        sql(
            "INSERT INTO collection (organization_id, project_id, collection_name) "
            "VALUES (%s, %s, 'sensors')",
            (org_id, project_id),
        )
        return project_id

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
