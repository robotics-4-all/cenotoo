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

app = Flask(__name__)
_conn = None


def _connect():
    global _conn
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
    return hashlib.sha256(raw.encode()).hexdigest()


def _query_one(sql, params, cursor_factory=None):
    """Run a query; on a dead connection reconnect once and retry once."""
    for attempt in (0, 1):
        try:
            with _conn.cursor(cursor_factory=cursor_factory) as cur:
                cur.execute(sql, params)
                return cur.fetchone()
        except (psycopg2.OperationalError, psycopg2.InterfaceError):
            if attempt:
                raise
            logger.warning("PostgreSQL connection lost, reconnecting")
            _connect()


def _lookup_key(hashed, project_id):
    try:
        return _query_one(
            "SELECT key_type FROM api_keys WHERE api_key=%s AND project_id=%s LIMIT 1",
            (hashed, project_id),
            psycopg2.extras.NamedTupleCursor,
        )
    except Exception as e:
        logger.error("PostgreSQL error (key lookup): %s", e)
        return None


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
    except Exception as e:
        logger.error("PostgreSQL error (topic lookup): %s", e)
        return False


@app.get("/health")
def health():
    try:
        _query_one("SELECT 1", None)
    except Exception as e:
        logger.error("Health check failed: %s", e)
        return {"status": "unhealthy"}, 503
    return {"status": "ok"}, 200


@app.post("/auth/user")
def auth_user():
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

    row = _lookup_key(_hash_key(password), project_id)
    if row is None or row.key_type not in ("write", "master"):
        logger.info("MQTT auth denied: no valid key for project %s", project_id)
        return {}, 403

    logger.info("MQTT auth allowed: project %s", project_id)
    return {}, 200


@app.post("/auth/acl")
def auth_acl():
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


def _handle_signal(signum, frame):
    logger.info("Received signal %d, shutting down", signum)
    sys.exit(0)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)
    _connect()
    app.run(host="0.0.0.0", port=8080, threaded=True)
