"""Kafka→Cassandra writer: consumes org.project.collection topics into Cassandra tables."""

import json
import logging
import os
import re
import signal
import time
import uuid
from datetime import datetime, timezone

from cassandra import InvalidRequest
from cassandra.auth import PlainTextAuthProvider
from cassandra.cluster import (  # pylint: disable=no-name-in-module  # members of compiled module
    Cluster,
    NoHostAvailable,
)
from confluent_kafka import Consumer, KafkaError, KafkaException

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
)
logger = logging.getLogger(__name__)

# Kafka and Cassandra configurations from environment variables
KAFKA_BOOTSTRAP_SERVERS = os.getenv("KAFKA_BOOTSTRAP_SERVERS", "localhost:9092")
KAFKA_USERNAME = os.getenv("KAFKA_USERNAME", "")
KAFKA_PASSWORD = os.getenv("KAFKA_PASSWORD", "")
KAFKA_SASL_MECHANISM = os.getenv("KAFKA_SASL_MECHANISM", "SCRAM-SHA-512")
KAFKA_SECURITY_PROTOCOL = os.getenv("KAFKA_SECURITY_PROTOCOL", "SASL_PLAINTEXT")
KAFKA_CONSUMER_GROUP = os.getenv("KAFKA_CONSUMER_GROUP", "cenotoo_cassandra_writer")
CASSANDRA_CONTACT_POINTS = [os.getenv("CASSANDRA_CONTACT_POINTS", "localhost")]
CASSANDRA_PORT = int(os.getenv("CASSANDRA_PORT", "9042"))
CASSANDRA_USERNAME = os.getenv("CASSANDRA_USERNAME", "")
CASSANDRA_PASSWORD = os.getenv("CASSANDRA_PASSWORD", "")

# Regex pattern to subscribe to all org.project.collection topics
TOPIC_PATTERN = "^[a-zA-Z0-9_]+\\.[a-zA-Z0-9_]+\\.[a-zA-Z0-9_]+$"

# Valid keyspace and table names: what the API accepts, including a leading digit
_VALID_IDENTIFIER = re.compile(r"^[a-zA-Z0-9_]+$")

_shutdown = False  # pylint: disable=invalid-name  # mutable flag; tests set it directly


def _signal_handler(signum, _frame):
    """Request a graceful shutdown on SIGTERM/SIGINT."""
    global _shutdown  # pylint: disable=global-statement  # tests read/write _mod._shutdown
    logger.info("Received signal %s, shutting down gracefully...", signum)
    _shutdown = True


signal.signal(signal.SIGTERM, _signal_handler)
signal.signal(signal.SIGINT, _signal_handler)


def _coerce_value(value, cql_type):
    """Convert JSON strings to the Python type matching the Cassandra column type."""
    if value is None or cql_type is None:
        return value
    if isinstance(value, str):
        type_name = getattr(cql_type, "typename", "")
        if type_name == "timestamp":
            try:
                return datetime.fromisoformat(value.replace("Z", "+00:00"))
            except (ValueError, AttributeError):
                pass
        elif type_name in ("uuid", "timeuuid"):
            try:
                return uuid.UUID(value)
            except (ValueError, AttributeError):
                pass
        elif type_name == "date":
            try:
                return datetime.strptime(value, "%Y-%m-%d").date()
            except (ValueError, AttributeError):
                pass
    return value


def _validate_identifier(name):
    """Validate that a CQL identifier contains only safe characters."""
    if not _VALID_IDENTIFIER.match(name):
        raise ValueError(
            f"Invalid CQL identifier: {name!r}. "
            "Only alphanumeric characters and underscores are allowed."
        )
    return name


def _quote(name):
    """Quote a CQL name. Cassandra lower-cases unquoted names, but the API creates quoted ones."""
    return '"' + name.replace('"', '""') + '"'


# Envelope metadata added by the MQTT/CoAP bridges; never a table column.
# A scalar "payload" is left in place: the column filter drops it unless the
# table really has a payload column.
_ENVELOPE_ONLY_KEYS = ("mqtt_topic", "client_id", "ts")

# How long (seconds) a cached system_schema.columns lookup stays valid, so that
# schema changes made through the API (PATCH /schema) are picked up.
_TABLE_COLUMNS_TTL = int(os.getenv("CASSANDRA_COLUMNS_TTL", "300"))


def _timestamp_to_day(value):
    """Return the UTC date (YYYY-MM-DD) of an ISO-8601 timestamp."""
    try:
        parsed = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except (ValueError, AttributeError):
        return datetime.now(timezone.utc).date().isoformat()

    if parsed.tzinfo is not None:
        parsed = parsed.astimezone(timezone.utc)
    return parsed.date().isoformat()


def _normalize_message(message_data, kafka_key=None):
    """Shape bridge envelopes like the REST /send_data documents the API produces.

    The payload and nested fields are flattened, bridge metadata is dropped, and the primary key
    columns (key, timestamp, day, id) are guaranteed to exist. Without them an
    INSERT into an API-created collection table is rejected as a schema mismatch.
    """
    document = _flatten_nested(_flatten_message(message_data))

    if kafka_key is not None:
        document["key"] = kafka_key
    for name in _ENVELOPE_ONLY_KEYS:
        document.pop(name, None)

    if not document.get("timestamp"):
        document["timestamp"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    if not document.get("day"):
        document["day"] = _timestamp_to_day(document["timestamp"])
    if not document.get("id"):
        document["id"] = str(uuid.uuid4())

    return document


# Cache of table column names keyed by (keyspace, table)
_table_columns_cache = {}


def _flatten_message(message_data):
    """Hoist a dict payload onto the top level so bridge envelopes map to table columns.

    Scalar payloads (raw strings, hex dumps) are left in place: they cannot map to
    a table column and are dropped later by the column filter.
    """
    payload = message_data.get("payload")
    if not isinstance(payload, dict):
        return message_data

    flattened = {name: value for name, value in message_data.items() if name != "payload"}
    flattened.update(payload)
    return flattened


def _flatten_nested(data, prefix=""):
    """Name nested fields like the API names their columns: {"a": {"b": 1}} -> {"a$b": 1}."""
    flattened = {}
    for name, value in data.items():
        if isinstance(value, dict):
            flattened.update(_flatten_nested(value, f"{prefix}{name}$"))
        else:
            flattened[prefix + name] = value
    return flattened


def _table_columns(session, keyspace, table):
    """Return the real column names of keyspace.table, or None when unknown.

    None means the lookup failed (or the table is not there yet) and the caller
    should fall back to using the message keys as-is.
    """
    cache_key = (keyspace, table)
    cached = _table_columns_cache.get(cache_key)
    if cached is not None:
        cached_columns, fetched_at = cached
        if time.monotonic() - fetched_at < _TABLE_COLUMNS_TTL:
            return cached_columns

    query = "SELECT column_name FROM system_schema.columns WHERE keyspace_name=%s AND table_name=%s"
    try:
        rows = session.execute(query, (keyspace, table))
        columns = {row.column_name for row in rows}
    except Exception as exc:  # pylint: disable=broad-exception-caught  # any driver error -> fallback
        logger.warning(
            "Could not read columns for %s.%s: %s — falling back to message keys",
            keyspace,
            table,
            exc,
        )
        return None

    if not columns:
        logger.warning("No columns found for %s.%s — falling back to message keys", keyspace, table)
        return None

    _table_columns_cache[cache_key] = (columns, time.monotonic())
    return columns


def _connect_cassandra(contact_points, port, username="", password="", max_retries=5):
    """Connect to Cassandra, retrying with backoff; re-raises after the last attempt."""
    auth_provider = None
    if username and password:
        auth_provider = PlainTextAuthProvider(username=username, password=password)

    for attempt in range(1, max_retries + 1):
        try:
            cluster = Cluster(contact_points, port=port, auth_provider=auth_provider)
            session = cluster.connect()
            logger.info("Connected to Cassandra (attempt %d/%d)", attempt, max_retries)
            return cluster, session
        except Exception:  # pylint: disable=broad-exception-caught  # retry boundary; re-raised on last try
            logger.warning(
                "Cassandra connection failed (attempt %d/%d)",
                attempt,
                max_retries,
                exc_info=True,
            )
            if attempt == max_retries:
                raise
            time.sleep(min(2**attempt, 30))
    # unreachable, but satisfies type checker
    raise RuntimeError("Failed to connect to Cassandra")


def _consumer_config():
    """Build the Kafka consumer configuration, with SASL when credentials are set."""
    consumer_config = {
        "bootstrap.servers": KAFKA_BOOTSTRAP_SERVERS,
        "group.id": KAFKA_CONSUMER_GROUP,
        "auto.offset.reset": "earliest",
        "enable.auto.commit": False,
        # Pick up topics of new collections quickly; the default is 5 minutes
        "topic.metadata.refresh.interval.ms": 10000,
    }
    if KAFKA_USERNAME and KAFKA_PASSWORD:
        consumer_config.update(
            {
                "security.protocol": KAFKA_SECURITY_PROTOCOL,
                "sasl.mechanism": KAFKA_SASL_MECHANISM,
                "sasl.username": KAFKA_USERNAME,
                "sasl.password": KAFKA_PASSWORD,
            }
        )
    return consumer_config


def _skip_kafka_error(msg, state):
    """Decide what to do with a Kafka error message.

    Returns True when the message is benign and should be skipped; raises
    KafkaException for real errors. `state` remembers the "no topics yet" notice.
    """
    err_code = msg.error().code()
    if err_code == KafkaError._PARTITION_EOF:  # pylint: disable=protected-access
        return True
    # On a fresh install no topics match TOPIC_PATTERN yet; broker
    # responds with UNKNOWN_TOPIC_OR_PART on every poll until the
    # first producer publishes. Treat it as benign — log once,
    # then keep polling. Topics auto-create when MQTT/CoAP/REST
    # produces a message and the regex subscription picks them up.
    if err_code == KafkaError.UNKNOWN_TOPIC_OR_PART:
        if not state["logged_no_topics"]:
            logger.info(
                "No Kafka topics match %s yet — waiting for first producer",
                TOPIC_PATTERN,
            )
            state["logged_no_topics"] = True
        time.sleep(5)
        return True
    raise KafkaException(msg.error())


def _parse_topic(topic):
    """Return (keyspace, table) for an org.project.collection topic, or None to skip it."""
    parts = topic.split(".")
    if len(parts) != 3:
        logger.warning("Skipping message from unexpected topic format: %s", topic)
        return None

    org, project, collection = parts
    try:
        return _validate_identifier(org), _validate_identifier(f"{project}_{collection}")
    except ValueError as exc:
        logger.warning("Skipping message — invalid identifiers in topic %s: %s", topic, exc)
        return None


def _message_columns(session, msg, keyspace_name, table_name):
    """Decode a Kafka message into row data restricted to the table's real columns.

    Returns None when no message key matches a column of the table.
    """
    raw_data = json.loads(msg.value().decode("utf-8"))
    flattened_keys = list(_flatten_message(raw_data))
    # Only a real Kafka key overrides the payload's primary key field
    kafka_key = msg.key().decode("utf-8") if msg.key() is not None else None
    message_data = _normalize_message(raw_data, kafka_key)

    table_columns = _table_columns(session, keyspace_name, table_name)
    if table_columns is None:
        return message_data

    candidate_keys = list(dict.fromkeys(flattened_keys + list(message_data)))
    skipped = [name for name in candidate_keys if name not in table_columns]
    message_data = {name: value for name, value in message_data.items() if name in table_columns}
    if not message_data:
        logger.warning(
            "Skipping message — no columns of %s.%s match topic %s keys: %s",
            keyspace_name,
            table_name,
            msg.topic(),
            skipped,
        )
        return None
    return message_data


def _ensure_prepared(session, prepared_cache, col_key, columns):
    """Prepare (and cache) the INSERT for col_key; return False on a schema mismatch."""
    if col_key in prepared_cache:
        return True

    keyspace_name, table_name = col_key[0], col_key[1]
    col_str = ", ".join(_quote(col) for col in columns)
    placeholders = ", ".join(["?"] * len(columns))
    query = (
        f"INSERT INTO {_quote(keyspace_name)}.{_quote(table_name)} "
        f"({col_str}) VALUES ({placeholders})"
    )
    try:
        prepared_cache[col_key] = session.prepare(query)
    except InvalidRequest as exc:
        logger.warning(
            "Skipping message — schema mismatch for %s.%s: %s",
            keyspace_name,
            table_name,
            exc,
        )
        return False
    logger.info(
        "Prepared new statement for %s.%s columns: %s",
        keyspace_name,
        table_name,
        columns,
    )
    return True


def _write_row(session, prepared_cache, col_key, message_data):
    """Insert one row. Bad rows are logged and skipped; Cassandra outages are re-raised."""
    keyspace_name, table_name = col_key[0], col_key[1]
    columns = sorted(message_data)
    prepared = prepared_cache[col_key]
    type_map = {meta[2]: meta[3] for meta in (prepared.column_metadata or [])}
    values = [_coerce_value(message_data[col], type_map.get(col)) for col in columns]
    try:
        session.execute(prepared, values)
    except TypeError as exc:
        logger.warning(
            "Skipping message — type coercion failed for %s.%s: %s",
            keyspace_name,
            table_name,
            exc,
        )
    except InvalidRequest as exc:
        # Bad row (e.g. null key): committing avoids a crash loop on this message
        prepared_cache.pop(col_key, None)
        _table_columns_cache.pop((keyspace_name, table_name), None)
        logger.warning(
            "Skipping message — invalid request for %s.%s: %s",
            keyspace_name,
            table_name,
            exc,
        )
    except NoHostAvailable:
        prepared_cache.pop(col_key, None)
        _table_columns_cache.pop((keyspace_name, table_name), None)
        # Raises if Cassandra is down, so the message stays uncommitted
        table_exists = session.execute(
            "SELECT table_name FROM system_schema.tables WHERE keyspace_name=%s AND table_name=%s",
            (keyspace_name, table_name),
        ).one()
        if table_exists:
            raise
        logger.warning("Skipping message: table %s.%s was deleted", keyspace_name, table_name)


def _store_message(session, prepared_cache, msg):
    """Write one Kafka message to Cassandra (or skip it with a warning)."""
    target = _parse_topic(msg.topic())
    if target is None:
        return
    keyspace_name, table_name = target

    message_data = _message_columns(session, msg, keyspace_name, table_name)
    if message_data is None:
        return

    # Sorted so the cached statement and the bound values share one column order
    columns = sorted(message_data)
    col_key = (keyspace_name, table_name, frozenset(columns))
    if _ensure_prepared(session, prepared_cache, col_key, columns):
        _write_row(session, prepared_cache, col_key, message_data)


def consume_and_store():
    """Consume all matching topics and store each message, committing after the write."""
    cluster, session = _connect_cassandra(
        CASSANDRA_CONTACT_POINTS, CASSANDRA_PORT, CASSANDRA_USERNAME, CASSANDRA_PASSWORD
    )

    # Cache for prepared statements keyed by (keyspace, table, frozenset of column names)
    prepared_cache = {}

    consumer = Consumer(_consumer_config())

    consumer.subscribe([TOPIC_PATTERN])
    logger.info("Subscribed to topic pattern: %s", TOPIC_PATTERN)

    error_state = {"logged_no_topics": False}

    try:
        while not _shutdown:
            msg = consumer.poll(1.0)
            if msg is None:
                continue
            if msg.error() and _skip_kafka_error(msg, error_state):
                continue

            _store_message(session, prepared_cache, msg)
            # Commit after a successful write; skipped (unwritable) messages are committed too
            consumer.commit(message=msg, asynchronous=False)

    except KeyboardInterrupt:
        logger.info("Interrupted by user")
    finally:
        logger.info("Closing consumer and Cassandra connections...")
        consumer.close()
        session.shutdown()
        cluster.shutdown()
        logger.info("Shutdown complete")


if __name__ == "__main__":
    consume_and_store()
