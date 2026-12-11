#!/usr/bin/env bash
# =============================================================================
# 07-deploy-cenotoo.sh — Deploy Cenotoo on k3s (kubectl apply)
# =============================================================================
# Applies manifests in dependency order: secrets -> kafka -> cassandra -> flink -> consumers -> api.
# Re-running is safe (kubectl apply is idempotent).
#
# Prerequisites: k3s (01), cert-manager (02), Strimzi (03), Flink operator (05)
# Optional:      monitoring stack (06)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MANIFEST_DIR="$(cd "$SCRIPT_DIR/../deploy/k8s" && pwd)"
NAMESPACE="${CENOTOO_NAMESPACE:-cenotoo}"

# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/domain.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/profile.sh"

info()  { printf '\033[1;34m[INFO]\033[0m  %s\n' "$*"; }
ok()    { printf '\033[1;32m[OK]\033[0m    %s\n' "$*"; }
warn()  { printf '\033[1;33m[WARN]\033[0m  %s\n' "$*"; }
fail()  { printf '\033[1;31m[FAIL]\033[0m  %s\n' "$*"; exit 1; }

export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

wait_for_pods() {
    local ns="$1" label="$2" timeout="${3:-300}" expected="${4:-1}"
    info "Waiting for pods ($label) ..."
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        local ready
        ready=$(kubectl get pods -n "$ns" -l "$label" --no-headers 2>/dev/null \
            | grep -c '1/1\|2/2\|Running' || true)
        if [ "$ready" -ge "$expected" ]; then return 0; fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    fail "Pods ($label) in $ns not ready within ${timeout}s"
}

wait_for_cassandra() {
    local ns="$1" timeout="${2:-300}"
    info "Waiting for Cassandra to be ready ..."
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        local phase ready
        phase=$(kubectl get pod cenotoo-cassandra-0 -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Pending")
        ready=$(kubectl get pod cenotoo-cassandra-0 -n "$ns" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null || echo "false")
        if [ "$phase" = "Running" ] && [ "$ready" = "true" ]; then return 0; fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    fail "Cassandra not ready within ${timeout}s"
}

# ---------------------------------------------------------------------------
# align_cassandra_password
# ---------------------------------------------------------------------------
# The Cassandra StatefulSet boots with the default cassandra/cassandra
# credentials. configure-secrets.sh writes a *random* password into the
# cenotoo-cassandra-superuser k8s secret. Without alignment, every consumer
# (api, cassandra-writer, ...) authenticates with the secret's random password
# and gets [Bad credentials] from Cassandra.
#
# This function is idempotent:
#   - if login with the secret password already works  -> no-op
#   - else wait for the default login to become ready (auth loads async
#     after pod Ready), then ALTER ROLE to the secret value with retries,
#     then re-verify.
# CQL string literals escape single-quote by doubling (''). Identifiers escape
# double-quote by doubling. Helpers below handle manual passwords with ', $, \.
cql_escape() {
    printf '%s' "$1" | sed "s/'/''/g"
}
cql_ident_escape() {
    printf '%s' "$1" | sed 's/"/""/g'
}
align_cassandra_password() {
    local ns="$1" pod="cenotoo-cassandra-0"
    local secret_user secret_pass

    if ! kubectl -n "$ns" get secret cenotoo-cassandra-superuser &>/dev/null; then
        warn "cenotoo-cassandra-superuser secret missing — skipping password alignment"
        return 0
    fi
    secret_user=$(kubectl -n "$ns" get secret cenotoo-cassandra-superuser -o jsonpath='{.data.username}' | base64 -d)
    secret_pass=$(kubectl -n "$ns" get secret cenotoo-cassandra-superuser -o jsonpath='{.data.password}' | base64 -d)
    if [ -z "$secret_user" ] || [ -z "$secret_pass" ]; then
        warn "cassandra superuser secret has empty username/password — skipping alignment"
        return 0
    fi

    info "Verifying Cassandra credentials match the k8s secret ..."
    if printf 'SELECT release_version FROM system.local;\n' \
        | kubectl exec -i -n "$ns" "$pod" -c cassandra -- \
            cqlsh -u "$secret_user" -p "$secret_pass" &>/dev/null; then
        ok "Cassandra password already aligned with secret"
        return 0
    fi

    warn "Cassandra password does not match secret - aligning via ALTER ROLE"
    esc_user=$(cql_ident_escape "$secret_user")
    esc_pass=$(cql_escape "$secret_pass")
    info "Waiting for Cassandra default login to become ready ..."
    elapsed=0
    until printf 'SELECT release_version FROM system.local;\n' \
        | kubectl exec -i -n "$ns" "$pod" -c cassandra -- \
            cqlsh -u cassandra -p cassandra &>/dev/null; do
        if [ "$elapsed" -ge 60 ]; then
            fail "Failed to ALTER ROLE: default cassandra/cassandra login never became ready; DB may hold a third password - see docs/k3s-setup.md troubleshooting)"
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    attempt=0
    altered=false
    while [ "$attempt" -lt 3 ]; do
        attempt=$((attempt + 1))
        if printf 'ALTER ROLE "%s" WITH PASSWORD = '\''%s'\'';\n' "$esc_user" "$esc_pass" \
            | kubectl exec -i -n "$ns" "$pod" -c cassandra -- \
                cqlsh -u cassandra -p cassandra 2>&1 | tail -3; then
            altered=true
            break
        fi
        warn "ALTER ROLE attempt $attempt/3 failed - retrying in 5s"
        sleep 5
    done
    if [ "$altered" != "true" ]; then
        fail "Failed to ALTER ROLE on Cassandra after 3 attempts"
    fi

    # Verify the change took effect — Cassandra is eventually-consistent for auth changes
    local elapsed=0
    while [ "$elapsed" -lt 30 ]; do
        if printf 'SELECT release_version FROM system.local;\n' \
            | kubectl exec -i -n "$ns" "$pod" -c cassandra -- \
                cqlsh -u "$secret_user" -p "$secret_pass" &>/dev/null; then
            ok "Cassandra password aligned with secret"
            return 0
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    fail "ALTER ROLE issued but new Cassandra password still not accepted after 30s"
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
info "Running preflight checks ..."

REQUIRED_CRDS=("kafkas.kafka.strimzi.io" "flinkdeployments.flink.apache.org")
for crd in "${REQUIRED_CRDS[@]}"; do
    if kubectl get crd "$crd" &>/dev/null; then
        ok "CRD found: $crd"
    else
        fail "Required CRD not found: $crd"
    fi
done

REQUIRED_IMAGES=("kafka-cassandra-consumer" "kafka-live-consumer" "custom-flink-image" "cenotoo-api")
images_missing=false
for img in "${REQUIRED_IMAGES[@]}"; do
    if sudo k3s ctr -n k8s.io images list -q 2>/dev/null | grep -q "$img"; then
        ok "Image found: $img"
    else
        warn "Image not found: $img"
        images_missing=true
    fi
done
if [ "$images_missing" = "true" ]; then
    warn "Run: ./scripts/build-images.sh --k3s"
fi

# ---------------------------------------------------------------------------
# Deploy
# ---------------------------------------------------------------------------
info "Applying namespace ..."
kubectl apply -f "$MANIFEST_DIR/00-namespace.yaml"

info "Applying secrets ..."
for example_file in "$MANIFEST_DIR"/01-secrets/*.yaml.example; do
    target="${example_file%.example}"
    if [ ! -f "$target" ]; then
        fail "Secret file missing: $(basename "$target"). Run ./scripts/configure-secrets.sh first."
    fi
done
kubectl apply -f "$MANIFEST_DIR/01-secrets/" -n "$NAMESPACE"

# kubectl never prunes objects dropped from a manifest: a cluster built with the
# old 3-controller + 2-broker pools keeps them, so applying 02-kafka/ on top
# would add a third pool (and its memory) instead of replacing anything.
legacy_pools="$(kubectl get kafkanodepool -n "$NAMESPACE" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | grep -E '^cenotoo-(controller|broker)$' || true)"
if [ -n "$legacy_pools" ]; then
    fail "Legacy Kafka node pools found ($(echo $legacy_pools)) — run: sudo ./scripts/rightsize-kafka.sh"
fi

info "Applying Kafka (Strimzi) ..."
kubectl apply -f "$MANIFEST_DIR/02-kafka/" -n "$NAMESPACE"
cenotoo_profile_apply kafka "$NAMESPACE"
wait_for_pods "$NAMESPACE" "strimzi.io/cluster=cenotoo-kafka,strimzi.io/kind=Kafka" 600 1
ok "Kafka is running"

info "Applying Cassandra ..."
kubectl apply -f "$MANIFEST_DIR/03-cassandra/" -n "$NAMESPACE"
cenotoo_profile_apply cassandra "$NAMESPACE"
wait_for_cassandra "$NAMESPACE" 300
ok "Cassandra is ready"

align_cassandra_password "$NAMESPACE"

# Pass aligned credentials to init-cassandra-schema.sh so it connects with the
# secret's password (its default is cassandra/cassandra, which we just changed).
if kubectl -n "$NAMESPACE" get secret cenotoo-cassandra-superuser &>/dev/null; then
    CASSANDRA_USER=$(kubectl -n "$NAMESPACE" get secret cenotoo-cassandra-superuser -o jsonpath='{.data.username}' | base64 -d)
    CASSANDRA_PASS=$(kubectl -n "$NAMESPACE" get secret cenotoo-cassandra-superuser -o jsonpath='{.data.password}' | base64 -d)
    export CASSANDRA_USER CASSANDRA_PASS
fi

info "Initializing Cassandra schema ..."
"$SCRIPT_DIR/init-cassandra-schema.sh"

info "Applying Flink ..."
kubectl apply -f "$MANIFEST_DIR/04-flink/" -n "$NAMESPACE"
cenotoo_profile_apply flink "$NAMESPACE"

info "Applying consumers ..."
kubectl apply -f "$MANIFEST_DIR/05-consumers/" -n "$NAMESPACE"

info "Applying public TLS (Traefik + certificate) ..."
if [ ! -f "$MANIFEST_DIR/cenotoo.env" ]; then
    warn "No domain config at $MANIFEST_DIR/cenotoo.env — skipping public TLS (deploy continues without public endpoints)."
    warn "Run scripts/set-domain.sh, then scripts/09-expose-api.sh to expose public endpoints."
else
    "$SCRIPT_DIR/09-expose-api.sh" --non-interactive
fi

info "Applying API ..."
kubectl apply -f "$MANIFEST_DIR/07-api/deployment.yaml" -n "$NAMESPACE"
kubectl apply -f "$MANIFEST_DIR/07-api/service.yaml" -n "$NAMESPACE"
# NOTE: 07-api/ingress.yaml.tpl is rendered+applied by 09-expose-api.sh
# (TLS block above) — never kubectl-applied raw from this script.

if kubectl get crd prometheusrules.monitoring.coreos.com &>/dev/null; then
    if [ -d "$MANIFEST_DIR/06-monitoring" ] && [ "$(ls -A "$MANIFEST_DIR/06-monitoring" 2>/dev/null)" ]; then
        info "Applying monitoring ..."
        kubectl apply -f "$MANIFEST_DIR/06-monitoring/" -n "$NAMESPACE"
    fi
else
    warn "Prometheus Operator not found — skipping monitoring"
fi

# ---------------------------------------------------------------------------
# Status
# ---------------------------------------------------------------------------
echo ""
echo "--- All pods ---"
kubectl get pods -n "$NAMESPACE" 2>/dev/null || echo "  (none yet)"
echo ""
ok "Cenotoo deployment complete"
info "Monitor: kubectl get pods -n $NAMESPACE -w"
