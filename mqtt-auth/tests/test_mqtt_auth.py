"""Integration tests: mqtt-auth authorizes keys through cenotoo_key_authorize."""
# pylint: disable=missing-function-docstring,redefined-outer-name

PUBLISH = 2
SUBSCRIBE = 4


def connect(client, project_id, password):
    response = client.post("/auth/user", json={"username": str(project_id), "password": password})
    return response.status_code


def acl(client, project_id, topic, acc):
    response = client.post(
        "/auth/acl", json={"username": str(project_id), "topic": topic, "acc": acc}
    )
    return response.status_code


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


def test_legacy_write_and_master_keys_authenticate_only_for_their_project(client, world, add_key):
    add_key("legacy-write", "write", project_id=world["a1"])
    add_key("legacy-master", "master", project_id=world["a1"])

    assert connect(client, world["a1"], "legacy-write") == 200
    assert connect(client, world["a1"], "legacy-master") == 200
    assert connect(client, world["a2"], "legacy-write") == 403
    assert connect(client, world["b1"], "legacy-master") == 403


def test_scoped_master_key_authenticates_for_any_project_in_granted_org(
    client, world, add_key, sql
):
    key_id = add_key("scoped-master", "master")
    grant_org(sql, key_id, world["org_a"])

    assert connect(client, world["a1"], "scoped-master") == 200
    assert connect(client, world["a2"], "scoped-master") == 200
    assert connect(client, world["b1"], "scoped-master") == 403


def test_scoped_write_key_authenticates_only_for_granted_project(client, world, add_key, sql):
    key_id = add_key("scoped-write", "write", organization_id=world["org_a"])
    grant_project(sql, key_id, world["a1"])

    assert connect(client, world["a1"], "scoped-write") == 200
    assert connect(client, world["a2"], "scoped-write") == 403
    assert connect(client, world["b1"], "scoped-write") == 403


def test_grant_removal_denies_next_connect(client, world, add_key, sql):
    key_id = add_key("scoped-write", "write", organization_id=world["org_a"])
    grant_project(sql, key_id, world["a1"])
    assert connect(client, world["a1"], "scoped-write") == 200

    sql("DELETE FROM api_key_projects WHERE api_key_id = %s", (key_id,))

    assert connect(client, world["a1"], "scoped-write") == 403


def test_read_keys_cannot_connect(client, world, add_key, sql):
    add_key("legacy-read", "read", project_id=world["a1"])
    key_id = add_key("scoped-read", "read", organization_id=world["org_a"])
    grant_project(sql, key_id, world["a1"])

    assert connect(client, world["a1"], "legacy-read") == 403
    assert connect(client, world["a1"], "scoped-read") == 403


def test_acl_allows_publish_to_own_collection_and_denies_subscribe(client, world, sql):
    sql(
        "INSERT INTO collection (organization_id, project_id, collection_name) "
        "VALUES (%s, %s, 'sensors')",
        (world["org_a"], world["a1"]),
    )

    assert acl(client, world["a1"], "acme/a1/sensors", PUBLISH) == 200
    assert acl(client, world["a1"], "acme/a1/sensors", SUBSCRIBE) == 403
    assert acl(client, world["a2"], "acme/a1/sensors", PUBLISH) == 403


def test_revoked_key_is_denied(client, world, add_key, sql):
    key_id = add_key("scoped-write", "write", organization_id=world["org_a"])
    grant_project(sql, key_id, world["a1"])
    assert connect(client, world["a1"], "scoped-write") == 200

    sql("UPDATE api_keys SET revoked_at = now() WHERE id = %s", (key_id,))

    assert connect(client, world["a1"], "scoped-write") == 403


def test_expired_key_is_denied(client, world, add_key):
    add_key(
        "legacy-write",
        "write",
        project_id=world["a1"],
        expires_at="2000-01-01T00:00:00Z",
    )

    assert connect(client, world["a1"], "legacy-write") == 403


def test_non_hex_legacy_key_is_hashed_and_authenticates(client, world, add_key):
    add_key("legacy-key_ABC.123", "write", project_id=world["a1"])

    assert connect(client, world["a1"], "legacy-key_ABC.123") == 200
    assert connect(client, world["a2"], "legacy-key_ABC.123") == 403


def test_empty_password_is_denied(client, world, add_key):
    add_key("", "write", project_id=world["a1"])

    assert connect(client, world["a1"], "") == 403
    response = client.post("/auth/user", json={"username": str(world["a1"])})
    assert response.status_code == 403


def test_successful_connect_records_last_used_at(client, world, add_key, sql):
    key_id = add_key("legacy-write", "write", project_id=world["a1"])

    assert connect(client, world["a1"], "legacy-write") == 200

    assert sql("SELECT last_used_at IS NOT NULL FROM api_keys WHERE id = %s", (key_id,)) == [
        (True,)
    ]


def test_last_used_at_is_throttled_to_once_a_minute(client, world, add_key, sql):
    key_id = add_key(
        "legacy-write",
        "write",
        project_id=world["a1"],
        last_used_at="2000-01-01T00:00:00Z",
    )
    assert connect(client, world["a1"], "legacy-write") == 200
    first = sql("SELECT last_used_at FROM api_keys WHERE id = %s", (key_id,))[0][0]

    assert connect(client, world["a1"], "legacy-write") == 200

    assert first.year > 2000
    assert sql("SELECT last_used_at FROM api_keys WHERE id = %s", (key_id,))[0][0] == first
