#!/usr/bin/env bash
# =============================================================================
# 11-deploy-flink-jobs.sh — Deploy Flink SQL Gateway + Flink Jobs API
#
# Applies the Phase 1 Flink live-aggregations feature:
#   1. Rebuilds custom-flink-image (SQL Gateway sidecar) and cenotoo-api
#   2. Applies updated Flink manifests (sidecar + ClusterIP service)
#   3. Waits for SQL Gateway readiness
#   4. Migrates Cassandra schema (adds flink_jobs table — idempotent)
#   5. Redeploys cenotoo-api with FLINK_SQL_GATEWAY_URL
#
# Safe to re-run — all operations are idempotent.
#
# Prerequisites: 07-deploy-cenotoo.sh, 08-deploy-api.sh
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
MANIFEST_DIR="$PROJECT_DIR/deploy/k8s"
NAMESPACE="${CENOTOO_NAMESPACE:-cenotoo}"
CASSANDRA_POD="${CASSANDRA_POD:-cenotoo-cassandra-0}"
CASSANDRA_USER="${CASSANDRA_USER:-cassandra}"
CASSANDRA_PASS="${CASSANDRA_PASS:-cassandra}"
CENOTOO_API_DIR="${CENOTOO_API_DIR:-$(cd "$PROJECT_DIR/../cenotoo-api" 2>/dev/null && pwd || echo "")}"

FLINK_IMAGE="custom-flink-image:latest"
API_IMAGE="cenotoo-api:latest"

export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/domain.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/profile.sh"
cenotoo_load_config
cenotoo_derive_hosts

BOLD='\033[1m'
RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
BLUE='\033[1;34m'
CYAN='\033[1;36m'
DIM='\033[2m'
RESET='\033[0m'

info()  { printf "${BLUE}▸${RESET}  %s\n" "$*"; }
ok()    { printf "${GREEN}✓${RESET}  %s\n" "$*"; }
warn()  { printf "${YELLOW}⚠${RESET}  %s\n" "$*"; }
fail()  { printf "${RED}✗${RESET}  %s\n" "$*"; exit 1; }
step()  { printf "\n${BOLD}[%s]${RESET} %s\n\n" "$1" "$2"; }

run_cql() {
    local stmt="$1"
    kubectl exec -n "$NAMESPACE" "$CASSANDRA_POD" -- \
        cqlsh -u "$CASSANDRA_USER" -p "$CASSANDRA_PASS" -e "$stmt" 2>&1
}

# The operator is the authority on the JobManager, not the pod list. Waiting on
# pods is wrong in both directions: `kubectl wait` on a selector with zero
# matches reports nothing useful, and a terminating predecessor keeps the
# condition false long after the replacement is healthy.
flink_jm_status() {
    kubectl get flinkdeployment cenotoo-flink -n "$NAMESPACE" \
        -o jsonpath='{.status.jobManagerDeploymentStatus}' 2>/dev/null || true
}

flink_diagnostics() {
    echo ""
    echo "--- flinkdeployment/cenotoo-flink ---"
    kubectl get flinkdeployment cenotoo-flink -n "$NAMESPACE" \
        -o jsonpath='{"jobManagerDeploymentStatus="}{.status.jobManagerDeploymentStatus}{"  lifecycleState="}{.status.lifecycleState}{"\n"}' \
        2>/dev/null || true
    echo ""
    echo "--- JobManager pods ---"
    local pods pod events
    pods="$(kubectl get pods -n "$NAMESPACE" \
        -l app=cenotoo-flink,component=jobmanager -o wide 2>/dev/null || true)"
    if [ -z "$pods" ] || [[ "$pods" == *"No resources found"* ]]; then
        echo "(none)"
        warn "The operator has not created a JobManager pod."
        warn "Inspect the operator: kubectl -n flink logs deploy/flink-kubernetes-operator --tail=50"
        return 0
    fi
    printf '%s\n' "$pods"
    for pod in $(kubectl get pods -n "$NAMESPACE" \
        -l app=cenotoo-flink,component=jobmanager -o name 2>/dev/null); do
        echo ""
        echo "--- $pod (events) ---"
        events="$(kubectl describe "$pod" -n "$NAMESPACE" 2>/dev/null | sed -n '/^Events:/,$p' || true)"
        printf '%s\n' "$events"
        # Scope the memory check to THIS pod's events. Namespace-wide events
        # still carry stale FailedScheduling warnings from earlier attempts and
        # produce confidently wrong conclusions.
        case "${events,,}" in
        *"insufficient memory"*)
            warn "Cause: this pod does not fit in node memory."
            warn "Fix: scripts/apply-profile.sh --profile small   (or resize the VM)"
            ;;
        esac
    done
}

wait_for_flink_jobmanager() {
    local timeout="${1:-300}" elapsed=0 status=""
    info "Waiting for the Flink operator to report the JobManager READY ..."
    while [ "$elapsed" -lt "$timeout" ]; do
        status="$(flink_jm_status)"
        if [ "$status" = "READY" ]; then
            # READY means the REST API answered. Confirm the Deployment settled
            # too, so the sql-gateway sidecar is actually serving.
            if ! kubectl rollout status deployment/cenotoo-flink -n "$NAMESPACE" \
                --timeout=90s >/dev/null 2>&1; then
                warn "JobManager READY but deployment rollout not complete — check the sql-gateway sidecar"
            fi
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    warn "Flink JobManager not READY within ${timeout}s (last status: ${status:-<none>}) — collecting diagnostics ..."
    flink_diagnostics
    fail "Flink JobManager not ready within ${timeout}s"
}

wait_for_deployment() {
    local name="$1" timeout="${2:-120}"
    local elapsed=0
    info "Waiting for deployment/$name ..."
    while [ "$elapsed" -lt "$timeout" ]; do
        local ready
        ready=$(kubectl get deployment "$name" -n "$NAMESPACE" \
            -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
        [ "${ready:-0}" -ge 1 ] && return 0
        sleep 5
        elapsed=$((elapsed + 5))
    done
    fail "Deployment $name not ready within ${timeout}s"
}

# =============================================================================
echo ""
printf "${CYAN}${BOLD}  ╔══════════════════════════════════════════════════╗${RESET}\n"
printf "${CYAN}${BOLD}  ║     Cenotoo — Deploy Flink Jobs (Phase 1)       ║${RESET}\n"
printf "${CYAN}${BOLD}  ╚══════════════════════════════════════════════════╝${RESET}\n"
echo ""

# ── Step 1: Preflight ────────────────────────────────────────────────────────
step "1/5" "Preflight checks"

command -v docker >/dev/null 2>&1 || fail "Docker not found"
ok "Docker found"

command -v kubectl >/dev/null 2>&1 || fail "kubectl not found"
ok "kubectl found"

command -v k3s >/dev/null 2>&1 || fail "k3s not found"
ok "k3s found"

kubectl get ns "$NAMESPACE" >/dev/null 2>&1 || fail "Namespace '$NAMESPACE' not found — run 07-deploy-cenotoo.sh first"
ok "Namespace '$NAMESPACE' exists"

kubectl get crd flinkdeployments.flink.apache.org >/dev/null 2>&1 || fail "Flink operator CRD not found — run 05-install-flink-operator.sh first"
ok "Flink operator CRD found"

kubectl get pod "$CASSANDRA_POD" -n "$NAMESPACE" >/dev/null 2>&1 || fail "Cassandra pod $CASSANDRA_POD not found — run 07-deploy-cenotoo.sh first"
ok "Cassandra pod found"

if [ -z "$CENOTOO_API_DIR" ] || [ ! -d "$CENOTOO_API_DIR" ]; then
    fail "cenotoo-api source not found. Set CENOTOO_API_DIR or clone it next to this repo."
fi
ok "cenotoo-api source: $CENOTOO_API_DIR"

# ── Step 2: Build + import images ────────────────────────────────────────────
step "2/5" "Build and import Docker images"

REBUILD=false
for arg in "$@"; do [ "$arg" = "--rebuild" ] && REBUILD=true; done

build_and_import() {
    local image="$1" context="$2"
    if [ "$REBUILD" = "false" ] && docker image inspect "$image" >/dev/null 2>&1; then
        ok "$image found locally — skipping build (use --rebuild to force)"
    else
        info "Building $image ..."
        docker build --pull=false -t "$image" "$context" --quiet || \
            fail "Build failed. Ensure base images are present: docker pull <base-image>"
        ok "Built $image"
    fi
    info "Importing $image into k3s ..."
    docker save "$image" | k3s ctr images import - >/dev/null
    ok "Imported $image"
}

build_and_import "$FLINK_IMAGE" "$PROJECT_DIR/flink"
build_and_import "$API_IMAGE"   "$CENOTOO_API_DIR"

# ── Step 3: Apply Flink manifests ────────────────────────────────────────────
step "3/5" "Apply Flink manifests and wait for SQL Gateway"

cenotoo_profile_load
FLINK_TMP="$(mktemp -d)"
trap 'rm -rf "$FLINK_TMP"' EXIT

# Fold the profile into the FlinkDeployment BEFORE it reaches the API. Patching
# the live CR after `kubectl apply` makes the operator reconcile twice
# (standard -> small); each cycle scales the JobManager Deployment to zero and
# deletes it, and the second can burn its full ~297s deletion timeout.
APPLY_PROFILE_AFTER_APPLY="false"
if cenotoo_profile_render_flink \
    "$MANIFEST_DIR/04-flink/flink-deployment.yaml" \
    "$FLINK_TMP/flink-deployment.yaml"; then
    info "Applying Flink manifests (profile '$CENOTOO_PROFILE' folded in) ..."
    for manifest in "$MANIFEST_DIR"/04-flink/*.yaml; do
        if [ "$(basename "$manifest")" = "flink-deployment.yaml" ]; then
            continue
        fi
        kubectl apply -f "$manifest" -n "$NAMESPACE"
    done
    kubectl apply -f "$FLINK_TMP/flink-deployment.yaml" -n "$NAMESPACE"
    ok "Flink manifests applied"
    ok "FlinkDeployment rendered with profile '$CENOTOO_PROFILE'"
else
    warn "Client-side profile render unavailable — applying manifests, then patching (two reconciles)"
    kubectl apply -f "$MANIFEST_DIR/04-flink/" -n "$NAMESPACE"
    ok "Flink manifests applied"
    APPLY_PROFILE_AFTER_APPLY="true"
fi

if [ "$APPLY_PROFILE_AFTER_APPLY" = "true" ]; then
    cenotoo_profile_apply flink "$NAMESPACE"
fi

# No manual `kubectl delete pod` here: a spec change is what makes the operator
# rebuild the JobManager. Deleting the pod ourselves interrupts an upgrade the
# operator is already running and lengthens the outage.
wait_for_flink_jobmanager 300
ok "Flink JobManager is ready (SQL Gateway sidecar included)"

# ── Step 4: Cassandra schema migration ───────────────────────────────────────
step "4/5" "Migrate Cassandra schema (flink_jobs table)"

# 07-deploy-cenotoo.sh's align_cassandra_password() rotates the Cassandra
# superuser password to the random value in cenotoo-cassandra-superuser.
# The script-level defaults (cassandra/cassandra) are stale once that has run,
# so pull the live credentials from the secret before talking to cqlsh.
if kubectl get secret cenotoo-cassandra-superuser -n "$NAMESPACE" >/dev/null 2>&1; then
    SECRET_USER=$(kubectl get secret cenotoo-cassandra-superuser -n "$NAMESPACE" \
        -o jsonpath='{.data.username}' 2>/dev/null | base64 -d 2>/dev/null || echo "")
    SECRET_PASS=$(kubectl get secret cenotoo-cassandra-superuser -n "$NAMESPACE" \
        -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null || echo "")
    if [ -n "$SECRET_USER" ] && [ -n "$SECRET_PASS" ]; then
        CASSANDRA_USER="$SECRET_USER"
        CASSANDRA_PASS="$SECRET_PASS"
        info "Using Cassandra credentials from cenotoo-cassandra-superuser secret"
    fi
fi

info "Applying flink_jobs table (IF NOT EXISTS) ..."
FLINK_JOBS_DDL="CREATE TABLE IF NOT EXISTS metadata.flink_jobs (id UUID PRIMARY KEY, collection_id UUID, project_id UUID, session_handle TEXT, operation_handle TEXT, job_type TEXT, config TEXT, sink_topic TEXT, status TEXT, created_at TIMESTAMP);"
run_cql "$FLINK_JOBS_DDL"
ok "metadata.flink_jobs table ready"

info "Verifying table ..."
TABLE_CHECK=$(run_cql "SELECT table_name FROM system_schema.tables WHERE keyspace_name='metadata' AND table_name='flink_jobs';")
if echo "$TABLE_CHECK" | grep -q "flink_jobs"; then
    ok "Verified: metadata.flink_jobs"
else
    fail "Table metadata.flink_jobs not found after migration"
fi

# ── Step 5: Redeploy API ─────────────────────────────────────────────────────
step "5/5" "Redeploy cenotoo-api"

info "Applying API deployment (includes FLINK_SQL_GATEWAY_URL) ..."
kubectl apply -f "$MANIFEST_DIR/07-api/" -n "$NAMESPACE"

info "Restarting API pods ..."
kubectl rollout restart deployment/cenotoo-api -n "$NAMESPACE"

wait_for_deployment "cenotoo-api" 120
ok "cenotoo-api is running"

# ── Summary ──────────────────────────────────────────────────────────────────
echo ""

printf "  ┌─────────────────────────────────────────────────────┐\n"
printf "  │  ${GREEN}${BOLD}Flink Jobs (Phase 1) deployed${RESET}                      │\n"
printf "  │                                                     │\n"
printf "  │  %-53s│\n" "SQL Gateway:  cenotoo-flink-sql-gateway:8083"
printf "  │                                                     │\n"
printf "  │  New endpoints:                                     │\n"
printf "  │  %-53s│\n" "POST /projects/{pid}/collections/{cid}/jobs"
printf "  │  %-53s│\n" "GET  /projects/{pid}/collections/{cid}/jobs"
printf "  │  %-53s│\n" "GET  /projects/{pid}/collections/{cid}/jobs/{jid}"
printf "  │  %-53s│\n" "DELETE /projects/{pid}/collections/{cid}/jobs/{jid}"
printf "  │  %-53s│\n" "GET  /projects/{pid}/jobs"
printf "  │                                                     │\n"
printf "  │  ${DIM}Docs: https://${CENOTOO_API_HOST}/docs${RESET}                    │\n"
printf "  └─────────────────────────────────────────────────────┘\n"
echo ""
ok "Done"
