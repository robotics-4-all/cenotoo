"""Unit tests for the CoAP bridge: envelope building, key hashing, inline auth, producer."""
# pylint: disable=protected-access,missing-function-docstring,missing-class-docstring
# pylint: disable=too-few-public-methods

import importlib.util
import os
import sys
import time
import types
import uuid
from unittest.mock import MagicMock, patch

import psycopg2

_BRIDGE_PATH = os.path.join(os.path.dirname(__file__), "..", "coap-bridge", "coap_bridge.py")
_spec = importlib.util.spec_from_file_location("coap_bridge", _BRIDGE_PATH)
assert _spec and _spec.loader

_aiocoap_mock = types.ModuleType("aiocoap")
_aiocoap_mock.POST = MagicMock(name="POST")
_aiocoap_mock.Message = MagicMock()
_aiocoap_mock.Context = MagicMock()


class _MockResource:
    pass


class _MockPathCapable:
    pass


class _MockSite:
    def __init__(self):
        self._resources = {}

    def add_resource(self, path, resource):
        pass

    def get_child(self, name, request):
        raise KeyError(name)

    def get_resources_as_linkheader(self):
        return ""


_resource_mod = types.ModuleType("aiocoap.resource")
_resource_mod.Resource = _MockResource
_resource_mod.PathCapable = _MockPathCapable
_resource_mod.Site = _MockSite
_resource_mod.WKCResource = MagicMock()

_codes_mod = types.ModuleType("aiocoap.numbers.codes")
_code_mock = MagicMock()
_code_mock.METHOD_NOT_ALLOWED = "4.05"
_code_mock.BAD_REQUEST = "4.00"
_code_mock.REQUEST_ENTITY_TOO_LARGE = "4.13"
_code_mock.UNAUTHORIZED = "4.01"
_code_mock.CHANGED = "2.04"
_codes_mod.Code = _code_mock

sys.modules["aiocoap"] = _aiocoap_mock
sys.modules["aiocoap.resource"] = _resource_mod
sys.modules["aiocoap.numbers"] = types.ModuleType("aiocoap.numbers")
sys.modules["aiocoap.numbers.codes"] = _codes_mod
sys.modules.setdefault("cassandra", MagicMock())
sys.modules.setdefault("cassandra.auth", MagicMock())
sys.modules.setdefault("cassandra.cluster", MagicMock())
sys.modules.setdefault("confluent_kafka", MagicMock())

_mod = importlib.util.module_from_spec(_spec)
sys.modules["coap_bridge"] = _mod
_spec.loader.exec_module(_mod)

_build_envelope = _mod._build_envelope
_build_producer = _mod._build_producer
_hash_key = _mod._hash_key
_authenticate = _mod._authenticate


class TestBuildEnvelope:
    def test_json_payload_is_parsed(self):
        raw = b'{"temperature": 22.5}'
        envelope = _build_envelope("org/project/collection", raw, "proj-uuid-123")

        assert envelope["coap_path"] == "org/project/collection"
        assert envelope["payload"] == {"temperature": 22.5}
        assert envelope["client_id"] == "proj-uuid-123"
        assert "ts" in envelope
        assert isinstance(envelope["ts"], int)

    def test_non_json_string_is_wrapped(self):
        raw = b"plain text value"
        envelope = _build_envelope("org/project/collection", raw, "proj-uuid-123")

        assert envelope["payload"] == "plain text value"

    def test_binary_non_utf8_is_hex_encoded(self):
        raw = bytes([0xFF, 0xFE, 0x00, 0x01])
        envelope = _build_envelope("org/project/collection", raw, "proj-uuid-123")

        assert envelope["payload"] == raw.hex()

    def test_timestamp_is_unix_milliseconds(self):
        before = int(time.time() * 1000)
        raw = b'{"x": 1}'
        envelope = _build_envelope("org/project/collection", raw, "proj-uuid-123")
        after = int(time.time() * 1000)

        assert before <= envelope["ts"] <= after

    def test_nested_json_preserved(self):
        raw = b'{"sensor": {"type": "temp", "value": 21.0}}'
        envelope = _build_envelope("org/project/collection", raw, "proj-uuid-123")

        assert envelope["payload"] == {"sensor": {"type": "temp", "value": 21.0}}

    def test_json_list_payload(self):
        raw = b"[1, 2, 3]"
        envelope = _build_envelope("org/project/collection", raw, "proj-uuid-123")

        assert envelope["payload"] == [1, 2, 3]

    def test_envelope_uses_coap_path_not_mqtt_topic(self):
        raw = b'{"x": 1}'
        envelope = _build_envelope("myorg/myproject/sensors", raw, "proj-uuid-123")

        assert "coap_path" in envelope
        assert "mqtt_topic" not in envelope


class TestHashKey:
    def test_returns_sha256_hex(self):
        result = _hash_key("secret123")
        assert len(result) == 64
        assert all(c in "0123456789abcdef" for c in result)

    def test_deterministic(self):
        assert _hash_key("abc") == _hash_key("abc")

    def test_different_keys_differ(self):
        assert _hash_key("key1") != _hash_key("key2")


def _make_pg_conn_coap(fetchone_values):
    mock_cursor = MagicMock()
    mock_cursor.__enter__ = MagicMock(return_value=mock_cursor)
    mock_cursor.__exit__ = MagicMock(return_value=False)
    mock_cursor.fetchone.side_effect = fetchone_values
    mock_conn = MagicMock()
    mock_conn.cursor.return_value = mock_cursor
    return mock_conn


class TestAuthenticate:
    def setup_method(self):
        _mod._pg_conn = None

    def teardown_method(self):
        _mod._pg_conn = None

    def _auth_rows(self, project_id, key_type="write"):
        """fetchone results for the path→project lookup, then cenotoo_key_authorize."""
        key_row = MagicMock()
        key_row.key_id = uuid.uuid4()
        key_row.key_type = key_type
        key_row.scope = "project"
        return [(project_id,), key_row]

    def test_valid_write_key_returns_project_id(self):
        project_id = uuid.uuid4()
        _mod._pg_conn = _make_pg_conn_coap(self._auth_rows(project_id, "write"))
        assert _authenticate("rawkey", "myorg", "myproject", "coll") == str(project_id)

    def test_valid_master_key_returns_project_id(self):
        project_id = uuid.uuid4()
        _mod._pg_conn = _make_pg_conn_coap(self._auth_rows(project_id, "master"))
        assert _authenticate("rawkey", "myorg", "myproject", "coll") == str(project_id)

    def test_read_key_is_rejected(self):
        _mod._pg_conn = _make_pg_conn_coap(self._auth_rows(uuid.uuid4(), "read"))
        assert _authenticate("rawkey", "myorg", "myproject", "coll") is None

    def test_unknown_collection_or_key_returns_none(self):
        # The JOIN query matches nothing when the collection (or key/org/project) is unknown
        conn = _make_pg_conn_coap([None])
        _mod._pg_conn = conn
        assert _authenticate("rawkey", "myorg", "myproject", "nope") is None
        cursor = conn.cursor.return_value
        sql, params = cursor.execute.call_args[0]
        assert "collection_name=%s" in sql
        assert params[-1] == "nope"

    def test_db_error_returns_none(self):
        mock_cursor = MagicMock()
        mock_cursor.__enter__ = MagicMock(return_value=mock_cursor)
        mock_cursor.__exit__ = MagicMock(return_value=False)
        mock_cursor.execute.side_effect = Exception("connection refused")
        mock_conn = MagicMock()
        mock_conn.cursor.return_value = mock_cursor
        _mod._pg_conn = mock_conn
        assert _authenticate("rawkey", "myorg", "myproject", "coll") is None

    def test_dead_connection_reconnects_and_retries(self):
        project_id = uuid.uuid4()
        dead = MagicMock()
        dead.cursor.side_effect = psycopg2.OperationalError("server closed")
        fresh = _make_pg_conn_coap(self._auth_rows(project_id))
        _mod._pg_conn = dead

        def fake_connect():
            _mod._pg_conn = fresh

        with patch.object(_mod, "_connect_postgres", fake_connect):
            assert _authenticate("rawkey", "o", "p", "c") == str(project_id)


class TestHealth:
    def test_503_when_db_down(self):
        _mod._pg_conn = _make_pg_conn_coap([None])
        _mod._pg_conn.cursor.return_value.execute.side_effect = Exception("down")
        with _mod._health_app.test_client() as c:
            assert c.get("/health").status_code == 503
        _mod._pg_conn = None

    def test_200_when_db_up(self):
        _mod._pg_conn = _make_pg_conn_coap([(1,)])
        with _mod._health_app.test_client() as c:
            assert c.get("/health").status_code == 200
        _mod._pg_conn = None


class TestRunProducer:
    def setup_method(self):
        _mod._shutdown = False

    def teardown_method(self):
        _mod._shutdown = False

    def test_buffer_error_retries_instead_of_dropping(self):
        producer = MagicMock()
        producer.produce.side_effect = [BufferError("full"), None]
        _mod._message_queue.put(("t", b"v"))
        _mod._shutdown = True
        _mod._run_producer(producer)
        assert producer.produce.call_count == 2
        producer.poll.assert_any_call(1)

    def test_delivery_callback_logs_error(self, caplog):
        msg = MagicMock()
        msg.topic.return_value = "t"
        with caplog.at_level("ERROR"):
            _mod._on_delivery("boom", msg)
        assert "delivery failed" in caplog.text

    def test_unexpected_exception_does_not_kill_thread(self):
        producer = MagicMock()
        producer.produce.side_effect = [RuntimeError("x"), None]
        _mod._message_queue.put(("t", b"1"))
        _mod._message_queue.put(("t", b"2"))
        _mod._shutdown = True
        _mod._run_producer(producer)
        assert producer.produce.call_count == 2


class TestBuildProducer:
    @patch("coap_bridge.KAFKA_USERNAME", "")
    @patch("coap_bridge.KAFKA_PASSWORD", "")
    @patch("coap_bridge.Producer")
    def test_no_sasl_without_credentials(self, mock_producer_cls):
        _build_producer()

        config = mock_producer_cls.call_args[0][0]
        assert "security.protocol" not in config
        assert "sasl.mechanism" not in config
        assert "bootstrap.servers" in config

    @patch("coap_bridge.KAFKA_USERNAME", "testuser")
    @patch("coap_bridge.KAFKA_PASSWORD", "secret")
    @patch("coap_bridge.KAFKA_SECURITY_PROTOCOL", "SASL_PLAINTEXT")
    @patch("coap_bridge.KAFKA_SASL_MECHANISM", "PLAIN")
    @patch("coap_bridge.Producer")
    def test_sasl_included_when_credentials_set(self, mock_producer_cls):
        _build_producer()

        config = mock_producer_cls.call_args[0][0]
        assert config["security.protocol"] == "SASL_PLAINTEXT"
        assert config["sasl.mechanism"] == "PLAIN"
        assert config["sasl.username"] == "testuser"
        assert config["sasl.password"] == "secret"
