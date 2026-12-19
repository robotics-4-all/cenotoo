"""E2E: health/ready + organizations get/update."""
# SDK imports are deferred so test collection works without the SDK installed.
# pylint: disable=import-outside-toplevel,missing-function-docstring

import pytest
from conftest import requires_api, unique_name

pytestmark = pytest.mark.e2e


@requires_api
def test_health_and_ready(admin_client):
    health = admin_client.health.health()
    assert health.status.lower() in ("ok", "up", "healthy", "200")
    ready = admin_client.health.ready()
    assert ready.status.lower() in ("ok", "up", "ready", "healthy")


@requires_api
def test_organization_get_and_update_roundtrip(admin_client, e2e_org):
    from nostradamus_ioto_sdk.exceptions import APIError

    org = e2e_org
    assert org.organization_id is not None
    assert org.organization_name
    original_desc = org.description or ""
    marker = unique_name("orgprobe")

    if not original_desc:
        # A unique marker is only useful when the original description can be
        # restored; the API treats an empty string as "field not provided", so
        # probe the capability before mutating the shared organization.
        try:
            cleared = admin_client.organizations.update(description="")
        except APIError as exc:
            pytest.skip(
                "server refuses to clear an empty organization description "
                f"(empty string is treated as 'not provided'): {exc}"
            )
        if cleared.description:
            pytest.skip(
                "server ignored description='' — restoring would leave "
                "residue on the shared organization"
            )

    try:
        updated = admin_client.organizations.update(description=f"{original_desc} {marker}".strip())
        assert marker in (updated.description or "")
    finally:
        restored = admin_client.organizations.update(description=original_desc)
        assert (restored.description or "") == original_desc
