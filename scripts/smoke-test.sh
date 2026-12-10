#!/usr/bin/env bash
# =============================================================================
# smoke-test.sh — Verify Cenotoo deployment health on k3s
#
# Checks: pods running, CRDs reconciled, endpoints reachable
# Usage:  ./scripts/smoke-test.sh [NAMESPACE] [RELEASE_NAME]
# =============================================================================
set -euo pipefail

NAMESPACE="${1:-cenotoo}"
RELEASE="${2:-cenotoo}"

export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

passed=0
failed=0
warnings=0

pass()  { printf '\033[1;32m  PASS\033[0m  %s\n' "$*"; passed=$((passed + 1)); }
fail()  { printf '\033[1;31m  FAIL\033[0m  %s\n' "$*"; failed=$((failed + 1)); }
warn()  { printf '\033[1;33m  WARN\033[0m  %s\n' "$*"; warnings=$((warnings + 1)); }
header(){ printf '\n\033[1;36m--- %s ---\033[0m\n' "$*"; }

# ---------------------------------------------------------------------------
header "Preflight"
# ---------------------------------------------------------------------------
if ! command -v kubectl >/dev/null 2>&1; then
    fail "Required command not found: kubectl"
    exit 1
fi
pass "kubectl available"

# ---------------------------------------------------------------------------
header "Namespace"
# ---------------------------------------------------------------------------
if kubectl get ns "$NAMESPACE" &>/dev/null; then
    pass "Namespace $NAMESPACE exists"
else
    fail "Namespace $NAMESPACE not found"
    printf '\n\033[1;31mCannot continue without namespace. Exiting.\033[0m\n'
    exit 1
fi

# ---------------------------------------------------------------------------
header "Pod Health"
# ---------------------------------------------------------------------------
pod_lines=$(kubectl get pods -n "$NAMESPACE" --no-headers 2>/dev/null | grep -v Terminating || true)
total_pods=$(printf '%s' "$pod_lines" | grep -c . || true)
if [ "$total_pods" -eq 0 ]; then
    fail "No pods found in $NAMESPACE"
else
    running=$(printf '%s' "$pod_lines" | grep -c 'Running' || true)
    pending=$(printf '%s' "$pod_lines" | grep -c 'Pending' || true)
    crash=$(printf '%s' "$pod_lines" | grep -cE 'CrashLoopBackOff|Error|ImagePullBackOff' || true)
    if [ "$running" -eq "$total_pods" ]; then
        pass "All $total_pods pods are Running"
    else
        fail "$running/$total_pods pods Running ($pending pending, $crash erroring)"
    fi
    not_ready=$(printf '%s' "$pod_lines" | awk -F'[/ ]' '{if($2!=$3) print $1}' || true)
    if [ -z "$not_ready" ]; then
        pass "All containers are Ready"
    else
        fail "Containers not ready: $not_ready"
    fi
fi

# ---------------------------------------------------------------------------
header "Kafka (Strimzi)"
# ---------------------------------------------------------------------------
kafka_name="${RELEASE}-kafka"

if kubectl get kafka "$kafka_name" -n "$NAMESPACE" &>/dev/null; then
    kafka_ready=$(kubectl get kafka "$kafka_name" -n "$NAMESPACE" \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "Unknown")
    if [ "$kafka_ready" = "True" ]; then
        pass "Kafka cluster '$kafka_name' is Ready"
    else
        fail "Kafka cluster '$kafka_name' status: $kafka_ready"
    fi

    broker_count=$(kubectl get pods -n "$NAMESPACE" \
        -l "strimzi.io/cluster=$kafka_name,strimzi.io/kind=Kafka" \
        --no-headers 2>/dev/null | grep -c 'Running' || true)
    pass "Kafka brokers running: $broker_count"
else
    fail "Kafka CR '$kafka_name' not found"
fi

if kubectl get kafkanodepool "${RELEASE}-controller" -n "$NAMESPACE" &>/dev/null; then
    pass "KafkaNodePool '${RELEASE}-controller' exists"
else
    fail "KafkaNodePool '${RELEASE}-controller' not found"
fi

if kubectl get kafkanodepool "${RELEASE}-broker" -n "$NAMESPACE" &>/dev/null; then
    pass "KafkaNodePool '${RELEASE}-broker' exists"
else
    fail "KafkaNodePool '${RELEASE}-broker' not found"
fi

if kubectl get kafkauser "${RELEASE}-consumer" -n "$NAMESPACE" &>/dev/null; then
    pass "KafkaUser '${RELEASE}-consumer' exists"
else
    warn "KafkaUser '${RELEASE}-consumer' not found"
fi

# ---------------------------------------------------------------------------
header "Cassandra (StatefulSet)"
# ---------------------------------------------------------------------------
cass_sts="${RELEASE}-cassandra"

if kubectl get statefulset "$cass_sts" -n "$NAMESPACE" &>/dev/null; then
    desired=$(kubectl get statefulset "$cass_sts" -n "$NAMESPACE" \
        -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "0")
    ready=$(kubectl get statefulset "$cass_sts" -n "$NAMESPACE" \
        -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
    if [ "${ready:-0}" = "$desired" ] && [ "$desired" != "0" ]; then
        pass "Cassandra StatefulSet '$cass_sts': $ready/$desired ready"
    else
        fail "Cassandra StatefulSet '$cass_sts': ${ready:-0}/$desired ready"
    fi
else
    fail "Cassandra StatefulSet '$cass_sts' not found"
fi

# ---------------------------------------------------------------------------
header "Flink (Flink Operator)"
# ---------------------------------------------------------------------------
flink_name="${RELEASE}-flink"

if kubectl get flinkdeployment "$flink_name" -n "$NAMESPACE" &>/dev/null; then
    flink_state=$(kubectl get flinkdeployment "$flink_name" -n "$NAMESPACE" \
        -o jsonpath='{.status.jobManagerDeploymentStatus}' 2>/dev/null || echo "Unknown")
    if [ "$flink_state" = "READY" ]; then
        pass "FlinkDeployment '$flink_name' JobManager is READY"
    else
        warn "FlinkDeployment '$flink_name' JobManager status: $flink_state"
    fi
else
    fail "FlinkDeployment '$flink_name' not found"
fi

# ---------------------------------------------------------------------------
header "Consumers"
# ---------------------------------------------------------------------------
for component in cassandra-writer live-consumer; do
    deploy_name="${RELEASE}-${component}"
    if kubectl get deployment "$deploy_name" -n "$NAMESPACE" &>/dev/null; then
        available=$(kubectl get deployment "$deploy_name" -n "$NAMESPACE" \
            -o jsonpath='{.status.availableReplicas}' 2>/dev/null || echo "0")
        desired=$(kubectl get deployment "$deploy_name" -n "$NAMESPACE" \
            -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "?")
        if [ "${available:-0}" = "$desired" ] && [ "$desired" != "0" ]; then
            pass "$deploy_name: $available/$desired replicas available"
        else
            fail "$deploy_name: ${available:-0}/$desired replicas available"
        fi
    else
        fail "Deployment '$deploy_name' not found"
    fi
done

# ---------------------------------------------------------------------------
header "Service Endpoints"
# ---------------------------------------------------------------------------
kafka_bootstrap_svc="${kafka_name}-kafka-bootstrap"
if kubectl get svc "$kafka_bootstrap_svc" -n "$NAMESPACE" &>/dev/null; then
    pass "Kafka bootstrap service exists: $kafka_bootstrap_svc"

    kafka_ep=$(kubectl get endpoints "$kafka_bootstrap_svc" -n "$NAMESPACE" \
        -o jsonpath='{.subsets[0].addresses[0].ip}' 2>/dev/null || echo "")
    if [ -n "$kafka_ep" ]; then
        pass "Kafka bootstrap has endpoints"
    else
        fail "Kafka bootstrap has no endpoints"
    fi
else
    fail "Kafka bootstrap service not found"
fi

cass_svc="${RELEASE}-cassandra"
if kubectl get svc "$cass_svc" -n "$NAMESPACE" &>/dev/null; then
    pass "Cassandra service exists: $cass_svc"
    cass_ep=$(kubectl get endpoints "$cass_svc" -n "$NAMESPACE" \
        -o jsonpath='{.subsets[0].addresses[0].ip}' 2>/dev/null || echo "")
    if [ -n "$cass_ep" ]; then
        pass "Cassandra service has endpoints"
    else
        fail "Cassandra service has no endpoints"
    fi
else
    fail "Cassandra service '$cass_svc' not found"
fi

# ---------------------------------------------------------------------------
header "Admin Account (PostgreSQL seed)"
# ---------------------------------------------------------------------------
# The API resolves users from PostgreSQL only, and nothing inside the cluster
# creates the first one. An empty users table leaves every pod healthy and every
# authenticated call 401, so pods being Ready is not enough: prove a login works.
CRED_FILE="${CENOTOO_CREDENTIALS_FILE:-$(cd "$(dirname "$0")/.." && pwd)/.secrets/credentials.txt}"
ADMIN_USERNAME="${CENOTOO_ADMIN_USERNAME:-}"
ADMIN_PASSWORD="${CENOTOO_ADMIN_PASSWORD:-}"
if [ -r "$CRED_FILE" ]; then
    # Canonical spelling first, then the bare alias older files carry. Grep by
    # pattern alone honoured whichever line came first, so the alias won.
    if [ -z "$ADMIN_USERNAME" ]; then
        ADMIN_USERNAME="$(grep -m1 '^CENOTOO_ADMIN_USERNAME=' "$CRED_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"' || true)"
        [ -n "$ADMIN_USERNAME" ] || ADMIN_USERNAME="$(grep -m1 '^ADMIN_USERNAME=' "$CRED_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"' || true)"
    fi
    if [ -z "$ADMIN_PASSWORD" ]; then
        ADMIN_PASSWORD="$(grep -m1 '^CENOTOO_ADMIN_PASSWORD=' "$CRED_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"' || true)"
        [ -n "$ADMIN_PASSWORD" ] || ADMIN_PASSWORD="$(grep -m1 '^ADMIN_PASSWORD=' "$CRED_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"' || true)"
    fi
fi

if [ -z "$ADMIN_USERNAME" ] || [ -z "$ADMIN_PASSWORD" ]; then
    # install.sh exports CENOTOO_REQUIRE_ADMIN=1: a login it cannot verify is a
    # failure there, not a warning. Standalone runs keep the softer behaviour.
    if [ "${CENOTOO_REQUIRE_ADMIN:-0}" = "1" ]; then
        fail "No admin credentials in $CRED_FILE or env — cannot verify login"
    else
        warn "No admin credentials in $CRED_FILE or env — cannot verify login"
    fi
else
    # The password travels on stdin, not in argv: kubectl's argv is readable by
    # every local user through /proc/<pid>/cmdline. `timeout` keeps a wedged
    # API pod from hanging the smoke test (and the installer) indefinitely.
    token_status=$(printf '%s\n' "$ADMIN_PASSWORD" | timeout 45 kubectl exec -i -n "$NAMESPACE" "deploy/${RELEASE}-api" -- \
        python3 -c '
import sys, urllib.error, urllib.parse, urllib.request
user = sys.argv[1]
pw = sys.stdin.readline().rstrip("\n")
body = urllib.parse.urlencode({"username": user, "password": pw}).encode()
try:
    print(urllib.request.urlopen("http://localhost:8000/api/v1/token", data=body, timeout=15).status)
except urllib.error.HTTPError as e:
    print(e.code)
except Exception:
    print("000")
' "$ADMIN_USERNAME" 2>/dev/null || echo "000")

    if [ "$token_status" = "200" ]; then
        pass "Admin user '$ADMIN_USERNAME' can obtain a token"
    else
        fail "Admin user '$ADMIN_USERNAME' cannot authenticate (POST /api/v1/token → $token_status)"
        printf '\033[1;33m         Seed it with: sudo ./scripts/init-postgres-schema.sh (or sudo ./scripts/reset-admin.sh)\033[0m\n'
    fi
fi

# ---------------------------------------------------------------------------
header "Summary"
# ---------------------------------------------------------------------------
total=$((passed + failed + warnings))
printf '\n  \033[1;32m%d passed\033[0m' "$passed"
if [ "$failed" -gt 0 ]; then
    printf ', \033[1;31m%d failed\033[0m' "$failed"
fi
if [ "$warnings" -gt 0 ]; then
    printf ', \033[1;33m%d warnings\033[0m' "$warnings"
fi
printf ' (out of %d checks)\n\n' "$total"

if [ "$failed" -gt 0 ]; then
    printf '\033[1;31mSMOKE TEST FAILED\033[0m\n'
    exit 1
else
    printf '\033[1;32mSMOKE TEST PASSED\033[0m\n'
    exit 0
fi
