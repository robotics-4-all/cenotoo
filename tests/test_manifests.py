"""Invariants for the Kafka manifests and the resource profile that patches them."""

import re
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
KAFKA_MANIFEST = ROOT / "deploy" / "k8s" / "02-kafka" / "kafka-cluster.yaml"
PROFILE_LIB = ROOT / "scripts" / "lib" / "profile.sh"


def kafka_docs():
    """Return the non-empty YAML documents in the Kafka manifest."""
    return [doc for doc in yaml.safe_load_all(KAFKA_MANIFEST.read_text()) if doc]


def node_pools():
    """Return the KafkaNodePool documents."""
    return [doc for doc in kafka_docs() if doc["kind"] == "KafkaNodePool"]


def replicate_settings():
    """Return the Kafka config keys that set replication factors or min ISR."""
    config = next(d for d in kafka_docs() if d["kind"] == "Kafka")["spec"]["kafka"]["config"]
    return {k: v for k, v in config.items() if "replication.factor" in k or k.endswith("min.isr")}


def test_replication_factor_never_exceeds_broker_count():
    """Replication settings must be satisfiable by the configured brokers."""
    brokers = sum(p["spec"]["replicas"] for p in node_pools() if "broker" in p["spec"]["roles"])
    settings = replicate_settings()
    assert settings
    for key, value in settings.items():
        assert int(value) <= brokers, f"{key}={value} but only {brokers} broker(s) exist"


def test_default_topology_is_a_single_dual_role_node():
    """The default topology is one node acting as controller and broker."""
    pools = node_pools()
    assert len(pools) == 1
    assert pools[0]["spec"]["replicas"] == 1
    assert set(pools[0]["spec"]["roles"]) == {"controller", "broker"}


def test_profile_patches_node_pools_that_exist():
    """Every node pool patched by profile.sh exists in the manifest."""
    patched = set(re.findall(r"kafkanodepool ([A-Za-z][\w.-]*)", PROFILE_LIB.read_text()))
    assert patched, "profile.sh patches no Kafka node pool"
    known = {p["metadata"]["name"] for p in node_pools()}
    assert patched <= known, f"profile.sh targets unknown pool(s): {sorted(patched - known)}"
