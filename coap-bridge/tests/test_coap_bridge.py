"""Integration tests: coap-bridge authorizes keys through cenotoo_key_authorize."""
# pylint: disable=missing-function-docstring,redefined-outer-name,protected-access


def publish(coap_bridge, key, path="acme/a1/sensors"):
    org, project, collection = path.split("/")
    return coap_bridge._authenticate(key, org, project, collection)


def grant_org(sql, key_id, org_id):
    sql(
        "INSERT INTO api_key_organizations (api_key_id, organization_id) VALUES (%s, %s)",
        (key_id, org_id),
    )


def grant_project(sql, key_id, project_id):
    sql(
        "INSERT INTO api_key_projects (api_key_id, project_id) VALUES (%s, %s)",
        (key_id, project_id),
    )


def test_legacy_write_and_master_keys_publish_only_to_their_project(coap_bridge, world, add_key):
    add_key("legacy-write", "write", project_id=world["a1"])
    add_key("legacy-master", "master", project_id=world["a1"])

    assert publish(coap_bridge, "legacy-write") == str(world["a1"])
    assert publish(coap_bridge, "legacy-master") == str(world["a1"])
    assert publish(coap_bridge, "legacy-write", "acme/a2/sensors") is None
    assert publish(coap_bridge, "legacy-master", "globex/b1/sensors") is None


def test_scoped_master_key_publishes_to_any_project_in_granted_org(
    coap_bridge, world, add_key, sql
):
    key_id = add_key("scoped-master", "master")
    grant_org(sql, key_id, world["org_a"])

    assert publish(coap_bridge, "scoped-master", "acme/a1/sensors") == str(world["a1"])
    assert publish(coap_bridge, "scoped-master", "acme/a2/sensors") == str(world["a2"])
    assert publish(coap_bridge, "scoped-master", "globex/b1/sensors") is None


def test_scoped_write_key_publishes_only_to_granted_project(coap_bridge, world, add_key, sql):
    key_id = add_key("scoped-write", "write", organization_id=world["org_a"])
    grant_project(sql, key_id, world["a1"])

    assert publish(coap_bridge, "scoped-write", "acme/a1/sensors") == str(world["a1"])
    assert publish(coap_bridge, "scoped-write", "acme/a2/sensors") is None
    assert publish(coap_bridge, "scoped-write", "globex/b1/sensors") is None


def test_read_keys_cannot_publish(coap_bridge, world, add_key, sql):
    add_key("legacy-read", "read", project_id=world["a1"])
    key_id = add_key("scoped-read", "read", organization_id=world["org_a"])
    grant_project(sql, key_id, world["a1"])

    assert publish(coap_bridge, "legacy-read") is None
    assert publish(coap_bridge, "scoped-read") is None


def test_unknown_collection_is_denied(coap_bridge, world, add_key):
    add_key("legacy-write", "write", project_id=world["a1"])

    assert publish(coap_bridge, "legacy-write", "acme/a1/nope") is None


def test_revoked_key_is_denied_immediately(coap_bridge, world, add_key, sql):
    key_id = add_key("scoped-write", "write", organization_id=world["org_a"])
    grant_project(sql, key_id, world["a1"])
    assert publish(coap_bridge, "scoped-write") == str(world["a1"])

    sql("UPDATE api_keys SET revoked_at = now() WHERE id = %s", (key_id,))

    assert publish(coap_bridge, "scoped-write") is None


def test_expired_key_is_denied(coap_bridge, world, add_key):
    add_key(
        "legacy-write",
        "write",
        project_id=world["a1"],
        expires_at="2000-01-01T00:00:00Z",
    )

    assert publish(coap_bridge, "legacy-write") is None


def test_grant_removal_denies_next_publish(coap_bridge, world, add_key, sql):
    key_id = add_key("scoped-write", "write", organization_id=world["org_a"])
    grant_project(sql, key_id, world["a1"])
    assert publish(coap_bridge, "scoped-write") == str(world["a1"])

    sql("DELETE FROM api_key_projects WHERE api_key_id = %s", (key_id,))

    assert publish(coap_bridge, "scoped-write") is None


def test_non_hex_legacy_key_is_hashed_and_publishes(coap_bridge, world, add_key):
    add_key("legacy-key_ABC.123", "write", project_id=world["a1"])

    assert publish(coap_bridge, "legacy-key_ABC.123") == str(world["a1"])
    assert publish(coap_bridge, "legacy-key_ABC.123", "acme/a2/sensors") is None


def test_empty_key_is_denied(coap_bridge, world, add_key):
    add_key("", "write", project_id=world["a1"])

    assert publish(coap_bridge, "") is None
    assert publish(coap_bridge, None) is None


def test_successful_publish_records_last_used_at(coap_bridge, world, add_key, sql):
    key_id = add_key("legacy-write", "write", project_id=world["a1"])

    assert publish(coap_bridge, "legacy-write") == str(world["a1"])

    assert sql("SELECT last_used_at IS NOT NULL FROM api_keys WHERE id = %s", (key_id,)) == [
        (True,)
    ]


def test_last_used_at_is_throttled_to_once_a_minute(coap_bridge, world, add_key, sql):
    key_id = add_key(
        "legacy-write",
        "write",
        project_id=world["a1"],
        last_used_at="2000-01-01T00:00:00Z",
    )
    assert publish(coap_bridge, "legacy-write") == str(world["a1"])
    first = sql("SELECT last_used_at FROM api_keys WHERE id = %s", (key_id,))[0][0]

    assert publish(coap_bridge, "legacy-write") == str(world["a1"])

    assert first.year > 2000
    assert sql("SELECT last_used_at FROM api_keys WHERE id = %s", (key_id,))[0][0] == first
