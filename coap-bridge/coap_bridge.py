"""CoAP ingestion bridge: authenticated POSTs to /{org}/{project}/{collection} go to Kafka."""

import asyncio
import hashlib
import json
import logging
import os
import queue
import signal
import threading
import time

import aiocoap
import psycopg2
import psycopg2.extras
from aiocoap import resource
from aiocoap.numbers.codes import Code
from confluent_kafka import Producer
from flask import Flask

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
)
logger = logging.getLogger(__name__)

# ── Configuration ─────────────────────────────────────────────────────────────

COAP_HOST = os.getenv("COAP_HOST", "::")
COAP_PORT = int(os.getenv("COAP_PORT", "5683"))
HEALTH_PORT = int(os.getenv("HEALTH_PORT", "8080"))
KAFKA_BOOTSTRAP_SERVERS = os.getenv("KAFKA_BOOTSTRAP_SERVERS", "localhost:9092")
KAFKA_USERNAME = os.getenv("KAFKA_USERNAME", "")
KAFKA_PASSWORD = os.getenv("KAFKA_PASSWORD", "")
KAFKA_SASL_MECHANISM = os.getenv("KAFKA_SASL_MECHANISM", "PLAIN")
KAFKA_SECURITY_PROTOCOL = os.getenv("KAFKA_SECURITY_PROTOCOL", "SASL_PLAINTEXT")
POSTGRES_HOST = os.getenv("POSTGRES_HOST", "localhost")
POSTGRES_PORT = int(os.getenv("POSTGRES_PORT", "5432"))
POSTGRES_DB = os.getenv("POSTGRES_DB", "cenotoo")
POSTGRES_USER = os.getenv("POSTGRES_USER", "cenotoo")
POSTGRES_PASSWORD = os.getenv("POSTGRES_PASSWORD", "cenotoo")
MAX_PAYLOAD_BYTES = int(os.getenv("MAX_PAYLOAD_BYTES", "1024"))

# ── Global state ──────────────────────────────────────────────────────────────

_shutdown = False  # pylint: disable=invalid-name  # mutable flag; tests set it directly
QUEUE_MAX = int(os.getenv("COAP_QUEUE_MAX", "10000"))
_message_queue = queue.Queue(maxsize=QUEUE_MAX)
_pg_conn = None  # pylint: disable=invalid-name  # mutable connection; tests replace it

# ── PostgreSQL auth ────────────────────────────────────────────────────────────


def _connect_postgres():
    """(Re)open the module-level PostgreSQL connection used for API-key lookups."""
    global _pg_conn  # pylint: disable=global-statement  # tests replace _mod._pg_conn
    _pg_conn = psycopg2.connect(
        host=POSTGRES_HOST,
        port=POSTGRES_PORT,
        dbname=POSTGRES_DB,
        user=POSTGRES_USER,
        password=POSTGRES_PASSWORD,
    )
    _pg_conn.autocommit = True
    logger.info("Connected to PostgreSQL at %s:%s", POSTGRES_HOST, POSTGRES_PORT)


def _hash_key(raw):
    """Return the SHA-256 hex digest under which API keys are stored."""
    return hashlib.sha256(raw.encode()).hexdigest()


def _fetch_one(sql, params, cursor_factory):
    """Execute a query on the current connection and return the first row."""
    with _pg_conn.cursor(cursor_factory=cursor_factory) as cur:
        cur.execute(sql, params)
        return cur.fetchone()


def _query_one(sql, params, cursor_factory=None):
    """Run a query; on a dead connection reconnect once and retry once."""
    try:
        return _fetch_one(sql, params, cursor_factory)
    except (psycopg2.OperationalError, psycopg2.InterfaceError):
        logger.warning("PostgreSQL connection lost, reconnecting")
        _connect_postgres()
    return _fetch_one(sql, params, cursor_factory)


def _resolve_project(org_segment, project_segment, collection_segment):
    """Return the id of the project owning this org/project/collection path, or None."""
    row = _query_one(
        "SELECT p.id FROM project p "
        "JOIN organization o ON o.id = p.organization_id "
        "JOIN collection c ON c.project_id = p.id "
        "WHERE o.organization_name=%s AND p.project_name=%s AND c.collection_name=%s "
        "LIMIT 1",
        (org_segment, project_segment, collection_segment),
    )
    return None if row is None else row[0]


def _lookup_key(hashed, project_id):
    """Return the key authorized for this project (live, granted), or None."""
    return _query_one(
        "SELECT key_id, key_type, scope FROM cenotoo_key_authorize(%s, %s)",
        (hashed, project_id),
        psycopg2.extras.NamedTupleCursor,
    )


def _touch_key(key_id):
    """Record key usage, at most once a minute per key; failures never affect auth."""
    try:
        with _pg_conn.cursor() as cur:
            cur.execute(
                "UPDATE api_keys SET last_used_at = now() WHERE id=%s "
                "AND (last_used_at IS NULL OR last_used_at < now() - interval '60 seconds')",
                (key_id,),
            )
    except Exception as exc:  # pylint: disable=broad-exception-caught  # usage stamp is best-effort
        logger.warning("PostgreSQL error (last_used_at update): %s", exc)


def _authenticate(raw_key, org_segment, project_segment, collection_segment):
    """Validate API key and ACL. Returns project_id string on success, None on failure.

    The URI segments must name an existing collection; its project is then checked
    with cenotoo_key_authorize, which accepts legacy project keys and scoped keys
    granted on the project or its organization. Only write/master keys may publish.
    """
    if not raw_key:
        return None
    try:
        project_id = _resolve_project(org_segment, project_segment, collection_segment)
        if project_id is None:
            logger.debug("CoAP auth denied: no collection for the given path")
            return None
        row = _lookup_key(_hash_key(raw_key), project_id)
    except Exception as exc:  # pylint: disable=broad-exception-caught  # any DB failure denies auth
        logger.error("PostgreSQL error (auth lookup): %s", exc)
        return None
    if row is None or row.key_type not in ("write", "master"):
        logger.debug("CoAP auth denied: no valid key for project %s", project_id)
        return None
    _touch_key(row.key_id)
    return str(project_id)


# ── Kafka producer ─────────────────────────────────────────────────────────────


def _build_producer():
    """Create the idempotent Kafka producer, with SASL when credentials are set."""
    config = {"bootstrap.servers": KAFKA_BOOTSTRAP_SERVERS, "enable.idempotence": True}
    if KAFKA_USERNAME and KAFKA_PASSWORD:
        config.update(
            {
                "security.protocol": KAFKA_SECURITY_PROTOCOL,
                "sasl.mechanism": KAFKA_SASL_MECHANISM,
                "sasl.username": KAFKA_USERNAME,
                "sasl.password": KAFKA_PASSWORD,
            }
        )
    return Producer(config)


def _on_delivery(err, msg):
    """Log Kafka delivery failures reported asynchronously by the producer."""
    if err is not None:
        logger.error("Kafka delivery failed for topic %s: %s", msg.topic(), err)


def _run_producer(producer):
    """Drain the message queue into Kafka until shutdown and the queue is empty."""
    while not _shutdown or not _message_queue.empty():
        try:
            kafka_topic, value = _message_queue.get(timeout=1.0)
        except queue.Empty:
            producer.poll(0)
            continue
        try:
            while True:
                try:
                    producer.produce(kafka_topic, value, on_delivery=_on_delivery)
                    break
                except BufferError:
                    logger.warning("Kafka producer buffer full, retrying topic %s", kafka_topic)
                    producer.poll(1)
            producer.poll(0)
        except Exception:  # pylint: disable=broad-exception-caught  # keep the producer thread alive
            logger.exception("Kafka produce error on topic %s", kafka_topic)
        finally:
            _message_queue.task_done()


def _build_envelope(coap_path, raw_payload, project_id):
    """Wrap a raw CoAP payload (JSON, text or hex) in the Kafka message envelope."""
    try:
        payload = json.loads(raw_payload.decode("utf-8"))
    except (json.JSONDecodeError, UnicodeDecodeError):
        logger.warning("Non-JSON payload on path %s, wrapping as string", coap_path)
        try:
            payload = raw_payload.decode("utf-8")
        except UnicodeDecodeError:
            payload = raw_payload.hex()
    return {
        "coap_path": coap_path,
        "payload": payload,
        "ts": int(time.time() * 1000),
        "client_id": project_id,
    }


# ── CoAP resource tree ─────────────────────────────────────────────────────────


def _extract_api_key(request):
    """Return the value of the ?key= URI query parameter, or None."""
    for q in request.opt.uri_query or ():
        if q.startswith("key="):
            return q[4:]
    return None


def _parse_ingest_request(request):
    """Validate method, path, size and key.

    Returns (error_response, None) on failure or (None, (org, project, collection, key)).
    """
    if request.code != aiocoap.POST:
        return aiocoap.Message(code=Code.METHOD_NOT_ALLOWED), None

    path = request.opt.uri_path or ()
    # Strip trailing empty segment produced by a trailing slash
    path = tuple(p for p in path if p)

    if len(path) != 3:
        return (
            aiocoap.Message(
                code=Code.BAD_REQUEST,
                payload=b"URI must be exactly /{org}/{project}/{collection}",
            ),
            None,
        )

    # Enforce payload size limit before any auth work
    if len(request.payload) > MAX_PAYLOAD_BYTES:
        return (
            aiocoap.Message(
                code=Code.REQUEST_ENTITY_TOO_LARGE,
                payload=b"Payload exceeds maximum allowed size",
            ),
            None,
        )

    # Extract API key from URI query string: ?key=<value>
    raw_key = _extract_api_key(request)
    if not raw_key:
        return (
            aiocoap.Message(
                code=Code.UNAUTHORIZED,
                payload=b"Missing ?key= query parameter",
            ),
            None,
        )

    org, project, collection = path
    return None, (org, project, collection, raw_key)


async def _handle_ingest(request, loop):
    """Core ingestion handler — shared by BridgeSite.render and render_to_pipe."""
    error_response, parsed = _parse_ingest_request(request)
    if error_response is not None:
        return error_response
    org, project, collection, raw_key = parsed

    # Authenticate + ACL check (blocking Cassandra → thread pool executor)
    project_id = await loop.run_in_executor(None, _authenticate, raw_key, org, project, collection)
    if project_id is None:
        logger.info("CoAP auth denied for /%s/%s/%s", org, project, collection)
        return aiocoap.Message(code=Code.UNAUTHORIZED, payload=b"Unauthorized")

    # Build envelope and enqueue for Kafka producer thread
    coap_path = f"{org}/{project}/{collection}"
    kafka_topic = f"{org}.{project}.{collection}"
    envelope = _build_envelope(coap_path, request.payload, project_id)
    try:
        # Non-blocking: this runs on the event loop; 5.03 tells the device to retry later
        _message_queue.put_nowait((kafka_topic, json.dumps(envelope).encode("utf-8")))
    except queue.Full:
        logger.error("Queue full, rejecting CoAP POST for %s", coap_path)
        return aiocoap.Message(code=Code.SERVICE_UNAVAILABLE, payload=b"Server busy")

    logger.info("CoAP POST accepted: %s → %s", coap_path, kafka_topic)
    return aiocoap.Message(code=Code.CHANGED)


class BridgeSite(resource.Site):
    """Site that routes /{org}/{project}/{collection} to the ingest handler.

    aiocoap's Site dispatches via _find_child_and_pathstripped_message which raises
    KeyError for unregistered paths — that KeyError is normally converted to
    error.NotFound in render/render_to_pipe. We intercept at that level so that
    any path not explicitly registered (i.e. not .well-known/core) falls through
    to _handle_ingest with the original request intact.
    """

    def __init__(self, loop):
        """Register the .well-known/core resource; other paths go to ingestion."""
        super().__init__()
        self._loop = loop
        self.add_resource(
            [".well-known", "core"],
            resource.WKCResource(self.get_resources_as_linkheader),
        )

    async def render(self, request):
        """Route registered resources normally and everything else to ingestion."""
        try:
            child, subrequest = self._find_child_and_pathstripped_message(request)
        except KeyError:
            return await _handle_ingest(request, self._loop)
        return await child.render(subrequest)

    async def render_to_pipe(self, request):
        """Pipe-based variant of render with the same routing rules."""
        try:
            child, subrequest = self._find_child_and_pathstripped_message(request.request)
        except KeyError:
            response = await _handle_ingest(request.request, self._loop)
            request.add_response(response)
            return None
        request.request = subrequest
        return await child.render_to_pipe(request)


# ── HTTP health endpoint ───────────────────────────────────────────────────────

_health_app = Flask("coap-bridge-health")


@_health_app.get("/health")
def health():
    """Liveness/readiness probe: reports only ok/unhealthy, details go to the log."""
    try:
        _query_one("SELECT 1", None)
    except Exception as exc:  # pylint: disable=broad-exception-caught  # probe must never raise
        logger.error("Health check failed: %s", exc)
        return {"status": "unhealthy"}, 503
    return {"status": "ok"}, 200


def _run_health_server():
    """Serve the HTTP health endpoint (runs in a daemon thread)."""
    logging.getLogger("werkzeug").setLevel(logging.WARNING)
    _health_app.run(host="0.0.0.0", port=HEALTH_PORT, threaded=True)


# ── Main ───────────────────────────────────────────────────────────────────────


async def _run_server():
    """Run the CoAP server until SIGTERM/SIGINT, then shut the context down."""
    loop = asyncio.get_running_loop()
    site = BridgeSite(loop)
    context = await aiocoap.Context.create_server_context(site, bind=(COAP_HOST, COAP_PORT))
    logger.info("CoAP server listening on %s:%s (UDP)", COAP_HOST or "[::]", COAP_PORT)

    stop = loop.create_future()

    def _on_signal():
        global _shutdown  # pylint: disable=global-statement  # tests read _mod._shutdown
        logger.info("Shutdown signal received")
        _shutdown = True
        if not stop.done():
            stop.set_result(None)

    loop.add_signal_handler(signal.SIGTERM, _on_signal)
    loop.add_signal_handler(signal.SIGINT, _on_signal)

    await stop
    logger.info("Stopping CoAP context...")
    await context.shutdown()


def main():
    """Start the producer thread, health server and CoAP server; drain on exit."""
    _connect_postgres()

    producer = _build_producer()
    producer_thread = threading.Thread(target=_run_producer, args=(producer,), daemon=True)
    producer_thread.start()
    logger.info("Kafka producer thread started")

    health_thread = threading.Thread(target=_run_health_server, daemon=True)
    health_thread.start()
    logger.info("HTTP health server started on port %s", HEALTH_PORT)

    try:
        asyncio.run(_run_server())
    finally:
        logger.info("Waiting for producer thread to drain queue...")
        producer_thread.join(timeout=10)
        logger.info("Flushing Kafka producer...")
        producer.flush(10)
        logger.info("Shutdown complete")


if __name__ == "__main__":
    main()
