"""MQTT auth service: HTTP backend for the Mosquitto go-auth plugin (user and ACL checks)."""

import hashlib
import logging
import os
import signal
import sys
import uuid

import psycopg2
import psycopg2.extras
from flask import Flask, request

psycopg2.extras.register_uuid()

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(name)s %(message)s",
)
logger = logging.getLogger(__name__)

POSTGRES_HOST = os.getenv("POSTGRES_HOST", "localhost")
POSTGRES_PORT = int(os.getenv("POSTGRES_PORT", "5432"))
POSTGRES_DB = os.getenv("POSTGRES_DB", "cenotoo")
POSTGRES_USER = os.getenv("POSTGRES_USER", "cenotoo")
POSTGRES_PASSWORD = os.getenv("POSTGRES_PASSWORD", "cenotoo")
MQTT_BRIDGE_USERNAME = os.getenv("MQTT_BRIDGE_USERNAME", "cenotoo-bridge")
MQTT_BRIDGE_PASSWORD = os.getenv("MQTT_BRIDGE_PASSWORD", "")
# Loopback by default: only the Mosquitto sidecar in the same pod calls these endpoints.
MQTT_AUTH_HOST = os.getenv("MQTT_AUTH_HOST", "127.0.0.1")

app = Flask(__name__)
_conn = None  # pylint: disable=invalid-name  # mutable connection; tests replace it


def _connect():
    """(Re)open the module-level PostgreSQL connection used for key lookups."""
    global _conn  # pylint: disable=global-statement  # tests replace _mod._conn
    _conn = psycopg2.connect(
        host=POSTGRES_HOST,
        port=POSTGRES_PORT,
        dbname=POSTGRES_DB,
        user=POSTGRES_USER,
        password=POSTGRES_PASSWORD,
    )
    _conn.autocommit = True
    logger.info("Connected to PostgreSQL at %s:%s", POSTGRES_HOST, POSTGRES_PORT)


def _hash_key(raw):
    """Return the SHA-256 hex digest under which API keys are stored."""
    return hashlib.sha256(raw.encode()).hexdigest()


def _fetch_one(sql, params, cursor_factory):
    """Execute a query on the current connection and return the first row."""
    with _conn.cursor(cursor_factory=cursor_factory) as cur:
        cur.execute(sql, params)
        return cur.fetchone()


def _query_one(sql, params, cursor_factory=None):
    """Run a query; on a dead connection reconnect once and retry once."""
    try:
        return _fetch_one(sql, params, cursor_factory)
    except (psycopg2.OperationalError, psycopg2.InterfaceError):
        logger.warning("PostgreSQL connection lost, reconnecting")
        _connect()
    return _fetch_one(sql, params, cursor_factory)


def _lookup_key(hashed, project_id):
    """Return the key authorized for this project (live, granted), or None (also on DB errors)."""
    try:
        return _query_one(
            "SELECT key_id, key_type, scope FROM cenotoo_key_authorize(%s, %s)",
            (hashed, project_id),
            psycopg2.extras.NamedTupleCursor,
        )
    except Exception as e:  # pylint: disable=broad-exception-caught  # any DB failure denies auth
        logger.error("PostgreSQL error (key lookup): %s", e)
        return None


def _touch_key(key_id):
    """Record key usage, at most once a minute per key; failures never affect auth."""
    try:
        with _conn.cursor() as cur:
            cur.execute(
                "UPDATE api_keys SET last_used_at = now() WHERE id=%s "
                "AND (last_used_at IS NULL OR last_used_at < now() - interval '60 seconds')",
                (key_id,),
            )
    except Exception as e:  # pylint: disable=broad-exception-caught  # usage stamp is best-effort
        logger.warning("PostgreSQL error (last_used_at update): %s", e)


def _topic_belongs_to_project(project_id, org_name, project_name, collection_name):
    """Check that the three topic segments name a collection of this project."""
    try:
        return (
            _query_one(
                "SELECT 1 FROM project p "
                "JOIN organization o ON o.id = p.organization_id "
                "JOIN collection c ON c.project_id = p.id "
                "WHERE p.id=%s AND o.organization_name=%s AND p.project_name=%s "
                "AND c.collection_name=%s",
                (project_id, org_name, project_name, collection_name),
            )
            is not None
        )
    except Exception as e:  # pylint: disable=broad-exception-caught  # any DB failure denies ACL
        logger.error("PostgreSQL error (topic lookup): %s", e)
        return False


@app.get("/health")
def health():
    """Liveness/readiness probe: reports only ok/unhealthy, details go to the log."""
    try:
        _query_one("SELECT 1", None)
    except Exception as e:  # pylint: disable=broad-exception-caught  # probe must never raise
        logger.error("Health check failed: %s", e)
        return {"status": "unhealthy"}, 503
    return {"status": "ok"}, 200


@app.post("/auth/user")
def auth_user():
    """mosquitto-go-auth user check: bridge superuser or project UUID + API key."""
    data = request.get_json(force=True, silent=True) or {}
    username = data.get("username", "")
    password = data.get("password", "")

    if username == MQTT_BRIDGE_USERNAME:
        if MQTT_BRIDGE_PASSWORD and password == MQTT_BRIDGE_PASSWORD:
            logger.info("MQTT auth allowed: bridge superuser")
            return {}, 200
        logger.info("MQTT auth denied: bad bridge credentials")
        return {}, 403

    try:
        project_id = uuid.UUID(username)
    except ValueError:
        logger.debug("MQTT auth denied: username is not a UUID: %s", username)
        return {}, 403

    if not password:
        logger.info("MQTT auth denied: no credential supplied for project %s", project_id)
        return {}, 403

    row = _lookup_key(_hash_key(password), project_id)
    if row is None or row.key_type not in ("write", "master"):
        logger.info("MQTT auth denied: no valid key for project %s", project_id)
        return {}, 403

    _touch_key(row.key_id)
    logger.info("MQTT auth allowed: project %s (%s key)", project_id, row.scope)
    return {}, 200


@app.post("/auth/acl")
def auth_acl():
    """mosquitto-go-auth ACL check: publish only to the project's own collections."""
    data = request.get_json(force=True, silent=True) or {}
    username = data.get("username", "")
    topic = data.get("topic", "")
    acc = data.get("acc", 0)

    if username == MQTT_BRIDGE_USERNAME:
        return {}, 200

    if acc != 2:
        logger.debug("MQTT ACL denied: non-publish acc=%d topic=%s", acc, topic)
        return {}, 403

    parts = topic.split("/")
    if len(parts) != 3 or any(not p for p in parts):
        logger.debug("MQTT ACL denied: invalid topic format: %s", topic)
        return {}, 403

    try:
        project_id = uuid.UUID(username)
    except ValueError:
        logger.debug("MQTT ACL denied: username is not a UUID: %s", username)
        return {}, 403

    if not _topic_belongs_to_project(project_id, *parts):
        logger.info("MQTT ACL denied: project %s has no collection for topic %s", username, topic)
        return {}, 403

    logger.info("MQTT ACL allowed: %s → %s", username, topic)
    return {}, 200


def _handle_signal(signum, _frame):
    """Exit cleanly on SIGTERM/SIGINT."""
    logger.info("Received signal %d, shutting down", signum)
    sys.exit(0)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)
    _connect()
    app.run(host=MQTT_AUTH_HOST, port=8080, threaded=True)
