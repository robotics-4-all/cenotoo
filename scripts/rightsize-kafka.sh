#!/usr/bin/env bash
# =============================================================================
# rightsize-kafka.sh — Rebuild Kafka as a single dual-role KRaft node
# -----------------------------------------------------------------------------
# Clusters deployed before the small-node topology ran 3 KRaft controllers plus
# 2 brokers (~7Gi of memory requests). The manifest now runs one pod that is
# both controller and broker with replication factor 1.
#
# Strimzi cannot change a node pool's roles in place, and topics replicated
# twice cannot live on a single broker, so this is a rebuild: Kafka topic data
# and consumer-group offsets are LOST. Cassandra, Postgres, the API and the
# bridges are untouched and reconnect on their own.
#
# Usage:
#   ./scripts/rightsize-kafka.sh --check        # report only, no changes
#   ./scripts/rightsize-kafka.sh --dry-run      # print the plan
#   sudo ./scripts/rightsize-kafka.sh           # asks for confirmation
#   sudo ./scripts/rightsize-kafka.sh --yes     # non-interactive
#   sudo ./scripts/rightsize-kafka.sh --yes --keep-pvcs
#
# Exit codes: 0 ok, 1 error
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
MANIFEST_DIR="${MANIFEST_DIR:-$PROJECT_DIR/deploy/k8s}"
NAMESPACE="${CENOTOO_NAMESPACE:-cenotoo}"
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

KAFKA_NAME="cenotoo-kafka"
NEW_POOL="cenotoo-dual-role"
CLUSTER_LABEL="strimzi.io/cluster=$KAFKA_NAME"
KAFKA_POD_LABEL="strimzi.io/name=$KAFKA_NAME-kafka"
RECREATE_TIMEOUT="${RECREATE_TIMEOUT:-600}"
POD=""

# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/ui.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/profile.sh"

CHECK_ONLY=false
DRY_RUN=false
ASSUME_YES=false
KEEP_PVCS=false

while [ $# -gt 0 ]; do
    case "$1" in
        --check)     CHECK_ONLY=true ;;
        --dry-run)   DRY_RUN=true ;;
        --yes|-y)    ASSUME_YES=true ;;
        --keep-pvcs) KEEP_PVCS=true ;;
        -h|--help)   sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) fail "Unknown option: $1 (try --help)" ;;
    esac
    shift
done

command -v kubectl >/dev/null || fail "kubectl not found"
kubectl get ns "$NAMESPACE" &>/dev/null || fail "Namespace '$NAMESPACE' not found"

if [ "$DRY_RUN" = "true" ]; then
    export CENOTOO_PROFILE_DRY_RUN=1
fi

run() {
    if [ "$DRY_RUN" = "true" ]; then
        printf '  [dry-run] %s\n' "$*" >&2
    else
        "$@"
    fi
}

report_state() {
    echo ""
    info "Kafka state in namespace '$NAMESPACE':"
    if ! kubectl get kafka "$KAFKA_NAME" -n "$NAMESPACE" &>/dev/null; then
        info "  no kafka/$KAFKA_NAME — the new topology will be created from scratch"
        return 0
    fi
    kubectl get kafkanodepool -n "$NAMESPACE" \
        -o custom-columns='POOL:.metadata.name,REPLICAS:.spec.replicas,ROLES:.spec.roles' 2>/dev/null || true
    echo ""
    kubectl get pods -n "$NAMESPACE" -l "$CLUSTER_LABEL" \
        -o custom-columns='POD:.metadata.name,PHASE:.status.phase,MEMREQ:.spec.containers[*].resources.requests.memory' 2>/dev/null || true
}

print_plan() {
    local pvc_note=""
    [ "$KEEP_PVCS" = "true" ] && pvc_note="   [skipped: --keep-pvcs]"
    echo ""
    info "Plan:"
    cat <<EOF
  1. delete kafka/$KAFKA_NAME (Kafka pods stop, topic data goes with them)
  2. delete every KafkaNodePool except '$NEW_POOL'
  3. delete the orphaned PVCs of those pools$pvc_note
  4. apply $MANIFEST_DIR/02-kafka/ (one $NEW_POOL pod, replication factor 1)
  5. apply resource profile '$CENOTOO_PROFILE'
  6. wait for Ready, then check roles, RF 1 and a produce/consume round-trip
EOF
}

old_pools() {
    kubectl get kafkanodepool -n "$NAMESPACE" \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
        | grep -v "^$NEW_POOL$" || true
}

old_pvcs() {
    kubectl get pvc -n "$NAMESPACE" \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
        | grep -E "^data-$KAFKA_NAME-" | grep -v -- "-$NEW_POOL-" || true
}

wait_for_cr_deletion() {
    local deadline=$(( SECONDS + 300 ))
    info "Waiting for kafka/$KAFKA_NAME to be finalized ..."
    while [ "$SECONDS" -lt "$deadline" ]; do
        if ! kubectl get kafka "$KAFKA_NAME" -n "$NAMESPACE" &>/dev/null; then
            ok "kafka/$KAFKA_NAME deleted"
            return 0
        fi
        sleep 3
    done
    return 1
}

wait_for_pods_gone() {
    info "Waiting for Kafka pods to terminate ..."
    kubectl wait --for=delete pod -n "$NAMESPACE" -l "$CLUSTER_LABEL" --timeout=300s >/dev/null 2>&1 || true
    kubectl delete pod -n "$NAMESPACE" -l "$CLUSTER_LABEL" --ignore-not-found >/dev/null 2>&1 || true
}

wait_for_ready() {
    local deadline=$(( SECONDS + RECREATE_TIMEOUT )) status
    info "Waiting for kafka/$KAFKA_NAME to report Ready (up to ${RECREATE_TIMEOUT}s) ..."
    while [ "$SECONDS" -lt "$deadline" ]; do
        status="$(kubectl get kafka "$KAFKA_NAME" -n "$NAMESPACE" \
            -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
        if [ "$status" = "True" ]; then
            ok "kafka/$KAFKA_NAME is Ready"
            return 0
        fi
        sleep 5
    done
    warn "kafka/$KAFKA_NAME did not become Ready within ${RECREATE_TIMEOUT}s"
    kubectl get pods -n "$NAMESPACE" -l "$CLUSTER_LABEL" 2>/dev/null || true
    kubectl get kafka "$KAFKA_NAME" -n "$NAMESPACE" \
        -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}{"\n"}{end}' 2>/dev/null || true
    return 1
}

kafka_exec() {
    kubectl exec -n "$NAMESPACE" "$POD" -c kafka -- "$@"
}

verify() {
    local roles described out
    roles="$(kubectl get kafkanodepool -n "$NAMESPACE" "$NEW_POOL" -o jsonpath='{.spec.roles}' 2>/dev/null || true)"
    case "$roles" in
        *controller*broker*|*broker*controller*) ok "pool $NEW_POOL has roles controller+broker" ;;
        *) warn "pool $NEW_POOL roles: ${roles:-<missing>} (expected controller+broker)" ;;
    esac

    POD="$(kubectl get pods -n "$NAMESPACE" -l "$KAFKA_POD_LABEL" \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    if [ -z "$POD" ]; then
        warn "no Kafka pod found — skipping topic checks"
        return 1
    fi

    info "Creating topic cenotoo.rightsize.check (RF 1) ..."
    kafka_exec /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 \
        --create --if-not-exists --topic cenotoo.rightsize.check \
        --partitions 1 --replication-factor 1 >/dev/null
    described="$(kafka_exec /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 \
        --describe --topic cenotoo.rightsize.check)"
    if echo "$described" | grep -q 'ReplicationFactor: 1'; then
        ok "topic cenotoo.rightsize.check is RF 1"
    else
        warn "topic cenotoo.rightsize.check is not RF 1"
    fi

    info "Producing and consuming one message ..."
    printf 'rightsize-ok\n' | kubectl exec -i -n "$NAMESPACE" "$POD" -c kafka -- \
        /opt/kafka/bin/kafka-console-producer.sh --bootstrap-server localhost:9092 \
        --topic cenotoo.rightsize.check >/dev/null
    out="$(timeout 30 kubectl exec -n "$NAMESPACE" "$POD" -c kafka -- \
        /opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server localhost:9092 \
        --topic cenotoo.rightsize.check --from-beginning --max-messages 1 2>/dev/null || true)"
    if [ "$out" = "rightsize-ok" ]; then
        ok "produce/consume round-trip works"
    else
        warn "produce/consume round-trip returned '${out}'"
    fi
    kafka_exec /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 \
        --delete --topic cenotoo.rightsize.check >/dev/null 2>&1 || true

    described="$(kafka_exec /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 \
        --describe --topic __consumer_offsets 2>/dev/null || true)"
    if echo "$described" | grep -q 'ReplicationFactor: 1'; then
        ok "__consumer_offsets is RF 1"
    else
        warn "__consumer_offsets is not RF 1 — check offsets.topic.replication.factor"
    fi
}

cenotoo_profile_load
cenotoo_profile_print
report_state

if [ "$CHECK_ONLY" = "true" ]; then
    print_plan
    info "--check specified — no changes made"
    fit_rc=0
    cenotoo_profile_check_fit "$NAMESPACE" || fit_rc=$?
    exit "$fit_rc"
fi

if kubectl get kafka "$KAFKA_NAME" -n "$NAMESPACE" &>/dev/null; then
    print_plan
    if [ "$ASSUME_YES" != "true" ] && [ "$DRY_RUN" != "true" ]; then
        echo ""
        warn "This deletes Kafka topic data. Cassandra and Postgres are not touched."
        answer=""
        read -r -p "Type 'yes' to continue: " answer || true
        [ "$answer" = "yes" ] || fail "Aborted — nothing changed"
    fi

    info "Deleting kafka/$KAFKA_NAME ..."
    run kubectl delete kafka "$KAFKA_NAME" -n "$NAMESPACE" --ignore-not-found --wait=false
    if [ "$DRY_RUN" != "true" ]; then
        wait_for_cr_deletion || fail "kafka/$KAFKA_NAME still exists — aborting before node pool deletion"
        wait_for_pods_gone
    fi

    while read -r pool; do
        [ -z "$pool" ] && continue
        info "Deleting kafkanodepool/$pool ..."
        run kubectl delete kafkanodepool "$pool" -n "$NAMESPACE" --ignore-not-found --timeout=120s
    done <<< "$(old_pools)"

    if [ "$KEEP_PVCS" != "true" ]; then
        while read -r pvc; do
            [ -z "$pvc" ] && continue
            info "Deleting pvc/$pvc ..."
            run kubectl delete pvc "$pvc" -n "$NAMESPACE" --ignore-not-found --timeout=120s
        done <<< "$(old_pvcs)"
    else
        warn "--keep-pvcs: old Kafka PVCs left in place, they still hold the old topic data:"
        warn "  kubectl get pvc -n $NAMESPACE | grep data-$KAFKA_NAME"
    fi
else
    info "No kafka/$KAFKA_NAME — creating the new topology from scratch"
fi

info "Applying $MANIFEST_DIR/02-kafka/ ..."
run kubectl apply -f "$MANIFEST_DIR/02-kafka/" -n "$NAMESPACE"
cenotoo_profile_apply kafka "$NAMESPACE"

if [ "$DRY_RUN" = "true" ]; then
    warn "--dry-run: stopping before the rollout"
    exit 0
fi

wait_for_ready
verify || true
cenotoo_profile_check_fit "$NAMESPACE" || true

echo ""
ok "Kafka rebuilt as a single dual-role node."
info "Consumers reconnect on their own — watch: kubectl get pods -n $NAMESPACE -w"
