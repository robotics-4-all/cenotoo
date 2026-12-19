"""Tests for the mqtt-auth sidecar (Mosquitto go-auth HTTP backend)."""
# pylint: disable=protected-access,missing-function-docstring,missing-class-docstring
# pylint: disable=too-few-public-methods

import importlib.util
import os
import sys
import uuid
from unittest.mock import MagicMock

import psycopg2

_AUTH_PATH = os.path.join(os.path.dirname(__file__), "..", "mqtt-auth", "mqtt_auth.py")
_spec = importlib.util.spec_from_file_location("mqtt_auth", _AUTH_PATH)
assert _spec and _spec.loader
_mod = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_mod)
sys.modules["mqtt_auth"] = _mod

_hash_key = _mod._hash_key
_lookup_key = _mod._lookup_key


def _make_row(**kwargs):
    row = MagicMock()
    for k, v in kwargs.items():
        setattr(row, k, v)
    return row


def _make_pg_conn(fetchone_return=None, side_effect=None):
    mock_cursor = MagicMock()
    mock_cursor.__enter__ = MagicMock(return_value=mock_cursor)
    mock_cursor.__exit__ = MagicMock(return_value=False)
    if side_effect is not None:
        mock_cursor.execute.side_effect = side_effect
    mock_cursor.fetchone.return_value = fetchone_return
    mock_conn = MagicMock()
    mock_conn.cursor.return_value = mock_cursor
    return mock_conn, mock_cursor


class TestHashKey:
    def test_returns_64_char_hex(self):
        result = _hash_key("somekey")
        assert len(result) == 64
        assert all(c in "0123456789abcdef" for c in result)

    def test_same_input_same_hash(self):
        assert _hash_key("abc") == _hash_key("abc")

    def test_different_inputs_different_hashes(self):
        assert _hash_key("abc") != _hash_key("xyz")


class TestLookupKey:
    def test_returns_row_on_hit(self):
        row = _make_row(key_type="write")
        conn, _ = _make_pg_conn(fetchone_return=row)
        _mod._conn = conn

        result = _lookup_key("hashed", uuid.uuid4())
        assert result.key_type == "write"

    def test_returns_none_on_db_error(self):
        conn, _ = _make_pg_conn(side_effect=Exception("connection refused"))
        _mod._conn = conn

        assert _lookup_key("hashed", uuid.uuid4()) is None

    def test_returns_none_when_no_row(self):
        conn, _ = _make_pg_conn(fetchone_return=None)
        _mod._conn = conn

        assert _lookup_key("hashed", uuid.uuid4()) is None


class TestAuthUser:
    def setup_method(self):
        _mod.MQTT_BRIDGE_USERNAME = "cenotoo-bridge"
        _mod.MQTT_BRIDGE_PASSWORD = "secret"
        conn, _ = _make_pg_conn(fetchone_return=None)
        _mod._conn = conn

    def _post(self, data):
        with _mod.app.test_client() as c:
            return c.post("/auth/user", json=data)

    def test_bridge_valid_credentials_allowed(self):
        r = self._post({"username": "cenotoo-bridge", "password": "secret", "clientid": "br1"})
        assert r.status_code == 200

    def test_bridge_wrong_password_denied(self):
        r = self._post({"username": "cenotoo-bridge", "password": "wrong", "clientid": "br1"})
        assert r.status_code == 403

    def test_bridge_empty_password_config_denied(self):
        _mod.MQTT_BRIDGE_PASSWORD = ""
        r = self._post({"username": "cenotoo-bridge", "password": "", "clientid": "br1"})
        assert r.status_code == 403

    def test_device_valid_write_key_allowed(self):
        project_id = uuid.uuid4()
        conn, _ = _make_pg_conn(fetchone_return=_make_row(key_type="write"))
        _mod._conn = conn
        r = self._post({"username": str(project_id), "password": "a" * 64, "clientid": "dev1"})
        assert r.status_code == 200

    def test_device_valid_master_key_allowed(self):
        project_id = uuid.uuid4()
        conn, _ = _make_pg_conn(fetchone_return=_make_row(key_type="master"))
        _mod._conn = conn
        r = self._post({"username": str(project_id), "password": "b" * 64, "clientid": "dev1"})
        assert r.status_code == 200

    def test_device_read_key_denied(self):
        project_id = uuid.uuid4()
        conn, _ = _make_pg_conn(fetchone_return=_make_row(key_type="read"))
        _mod._conn = conn
        r = self._post({"username": str(project_id), "password": "c" * 64, "clientid": "dev1"})
        assert r.status_code == 403

    def test_device_key_not_found_denied(self):
        conn, _ = _make_pg_conn(fetchone_return=None)
        _mod._conn = conn
        r = self._post({"username": str(uuid.uuid4()), "password": "d" * 64, "clientid": "dev1"})
        assert r.status_code == 403

    def test_invalid_uuid_username_denied(self):
        r = self._post({"username": "not-a-uuid", "password": "key", "clientid": "dev1"})
        assert r.status_code == 403

    def test_empty_body_uses_defaults_and_denies(self):
        r = self._post({})
        assert r.status_code == 403


class TestAuthAcl:
    def setup_method(self):
        _mod.MQTT_BRIDGE_USERNAME = "cenotoo-bridge"
        _mod.MQTT_BRIDGE_PASSWORD = "secret"
        conn, _ = _make_pg_conn(fetchone_return=None)
        _mod._conn = conn

    def _post(self, data):
        with _mod.app.test_client() as c:
            return c.post("/auth/acl", json=data)

    def test_bridge_allowed_any_topic(self):
        r = self._post({"username": "cenotoo-bridge", "topic": "x/y/z", "acc": 1})
        assert r.status_code == 200

    def test_device_publish_valid_topic_allowed(self):
        project_id = uuid.uuid4()
        _mod._conn, cursor = _make_pg_conn(fetchone_return=(1,))
        r = self._post({"username": str(project_id), "topic": "acme/iot/sensors", "acc": 2})
        assert r.status_code == 200
        assert cursor.execute.call_args[0][1] == (project_id, "acme", "iot", "sensors")

    def test_device_subscribe_denied(self):
        r = self._post({"username": str(uuid.uuid4()), "topic": "acme/iot/sensors", "acc": 1})
        assert r.status_code == 403

    def test_device_two_segment_topic_denied(self):
        r = self._post({"username": str(uuid.uuid4()), "topic": "acme/iot", "acc": 2})
        assert r.status_code == 403

    def test_device_four_segment_topic_denied(self):
        r = self._post({"username": str(uuid.uuid4()), "topic": "acme/iot/s/x", "acc": 2})
        assert r.status_code == 403

    def test_device_empty_segment_denied(self):
        r = self._post({"username": str(uuid.uuid4()), "topic": "acme//sensors", "acc": 2})
        assert r.status_code == 403

    def test_topic_of_another_project_denied(self):
        _mod._conn, _ = _make_pg_conn(fetchone_return=None)
        r = self._post({"username": str(uuid.uuid4()), "topic": "other/iot/sensors", "acc": 2})
        assert r.status_code == 403

    def test_database_error_denied(self):
        _mod._conn, _ = _make_pg_conn(side_effect=Exception("timeout"))
        r = self._post({"username": str(uuid.uuid4()), "topic": "acme/iot/sensors", "acc": 2})
        assert r.status_code == 403

    def test_invalid_username_uuid_denied(self):
        _mod._conn, _ = _make_pg_conn(fetchone_return=(1,))
        r = self._post({"username": "not-a-uuid", "topic": "acme/iot/sensors", "acc": 2})
        assert r.status_code == 403


class TestHealthEndpoint:
    def test_returns_200(self):
        _mod._conn, _ = _make_pg_conn(fetchone_return=(1,))
        with _mod.app.test_client() as c:
            r = c.get("/health")
            assert r.status_code == 200

    def test_returns_503_when_db_down(self):
        _mod._conn, _ = _make_pg_conn(side_effect=Exception("db down"))
        with _mod.app.test_client() as c:
            assert c.get("/health").status_code == 503


class TestReconnect:
    def test_dead_connection_reconnects_and_retries(self):
        dead, _ = _make_pg_conn(side_effect=psycopg2.OperationalError("server closed"))
        fresh, _ = _make_pg_conn(fetchone_return=_make_row(key_type="write"))
        _mod._conn = dead

        def fake_connect():
            _mod._conn = fresh

        original = _mod._connect
        _mod._connect = fake_connect
        try:
            result = _lookup_key("hashed", uuid.uuid4())
        finally:
            _mod._connect = original
        assert result.key_type == "write"
