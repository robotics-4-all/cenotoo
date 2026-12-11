#!/usr/bin/env bash
# =============================================================================
# scripts/lib/profile.sh — Resource profile library (standard | small)
# -----------------------------------------------------------------------------
# Source-only library. Do NOT execute directly.
#
# Why this exists
#   The manifests are sized for a 32 GB host (standard). On a ~13 GB host the
#   Flink JobManager and TaskManagers never schedule ("Insufficient memory")
#   and 11-deploy-flink-jobs.sh times out after 300s with no explanation.
#   The 'small' profile lowers memory requests so the full stack fits.
#
# Profile source precedence
#   1. $CENOTOO_PROFILE (or $PROFILE) exported by the caller
#   2. PROFILE=... in $PROJECT_DIR/.install.conf (grepped, never sourced —
#      that file contains secrets)
#   3. "standard"
#
# Provides:
#   cenotoo_profile_load            — resolve + validate CENOTOO_PROFILE
#   cenotoo_profile_detect          — guess a profile from node allocatable RAM
#   cenotoo_profile_render_flink    — fold the profile into a manifest offline
#   cenotoo_profile_print           — show the active profile's requests
#   cenotoo_profile_apply <what>    — patch kafka|cassandra|flink|all in-cluster
#   cenotoo_profile_check_fit [ns]  — compare node allocatable vs requests
#   cenotoo_profile_check_kafka_topology [ns] — brokers vs replication factor
#   cenotoo_mem_mib <quantity>      — convert a K8s memory quantity to MiB
#
# Idempotent: re-applying the same profile is a no-op. Switching profiles
# (small -> standard) restores the manifest defaults.
#
# Dry run: CENOTOO_PROFILE_DRY_RUN=1 prints the kubectl calls without running.
# =============================================================================
# ---- Guard against double-sourcing ----------------------------------------
if [ "${_CENOTOO_PROFILE_SH_LOADED:-}" = "1" ]; then return 0; fi
_CENOTOO_PROFILE_SH_LOADED=1

# ---- Resolve project root from this script's path (never hardcode) --------
_CENOTOO_PROFILE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_CENOTOO_PROFILE_PROJECT_DIR="$(cd "$_CENOTOO_PROFILE_LIB_DIR/../.." && pwd)"
PROJECT_DIR="${PROJECT_DIR:-$_CENOTOO_PROFILE_PROJECT_DIR}"

# ---- Reuse shared UI helpers (info/ok/warn/fail) without clobbering -------
if ! command -v fail &>/dev/null; then
    # shellcheck disable=SC1091
    source "$_CENOTOO_PROFILE_LIB_DIR/ui.sh"
fi

CENOTOO_PROFILES="standard small"

# ---- Memory arithmetic -----------------------------------------------------
# Convert a Kubernetes memory quantity (2Gi, 512Mi, 1024m, 13224124Ki, ...)
# to whole MiB. Unknown/empty input yields 0 rather than an arithmetic error.
cenotoo_mem_mib() {
    local q="${1:-}"
    case "$q" in
        "") echo 0 ;;
        *Ki) echo $(( ${q%Ki} / 1024 )) ;;
        *Mi) echo $(( ${q%Mi} )) ;;
        *Gi) echo $(( ${q%Gi} * 1024 )) ;;
        *Ti) echo $(( ${q%Ti} * 1024 * 1024 )) ;;
        *k)  echo $(( ${q%k} / 1024 )) ;;
        *K)  echo $(( ${q%K} / 1024 )) ;;
        *M)  echo $(( ${q%M} * 1000 / 1024 / 1024 )) ;;
        *G)  echo $(( ${q%G} * 1000 * 1000 / 1024 / 1024 )) ;;
        *m)  echo $(( ${q%m} / 1000 / 1024 )) ;;
        *)   echo $(( ${q:-0} / 1024 / 1024 )) ;;
    esac
}

# ---- Profile resolution ----------------------------------------------------
cenotoo_profile_load() {
    local conf="${CONF_FILE:-$PROJECT_DIR/.install.conf}"

    if [ -z "${CENOTOO_PROFILE:-}" ]; then
        if [ -n "${PROFILE:-}" ]; then
            CENOTOO_PROFILE="$PROFILE"
        elif [ -f "$conf" ]; then
            # grep, not source: .install.conf holds secrets
            CENOTOO_PROFILE="$(grep -E '^PROFILE=' "$conf" 2>/dev/null \
                | tail -1 | cut -d= -f2- | tr -d '"' || true)"
        fi
    fi
    CENOTOO_PROFILE="${CENOTOO_PROFILE:-standard}"

    case "$CENOTOO_PROFILE" in
        standard|small) ;;
        *) fail "Unknown resource profile '$CENOTOO_PROFILE' (expected: $CENOTOO_PROFILES)" ;;
    esac
    export CENOTOO_PROFILE PROFILE="$CENOTOO_PROFILE"
}

# Guess a profile from the node's allocatable memory. Only a fallback for
# callers with no explicit profile and no saved PROFILE= — it keeps
# apply-profile.sh --check from recommending 'standard' on a host that cannot
# possibly run it. Returns 1 when the cluster cannot be queried.
cenotoo_profile_detect() {
    local alloc
    alloc="$(kubectl get node -o jsonpath='{.items[0].status.allocatable.memory}' 2>/dev/null || true)"
    [ -z "$alloc" ] && return 1
    if [ "$(cenotoo_mem_mib "$alloc")" -ge 26000 ]; then
        echo standard
    else
        echo small
    fi
}

# ---- What each profile asks for (MiB of memory requests) -------------------
cenotoo_profile_flink_planned_mib() {
    if [ "$CENOTOO_PROFILE" = "small" ]; then
        echo $(( 1024 + 512 + 1536 ))        # JM + sql-gateway + 1 TaskManager
    else
        echo $(( 2048 + 512 + 4096 + 4096 )) # JM + sql-gateway + 2 TaskManagers
    fi
}

cenotoo_profile_print() {
    echo ""
    echo "  Resource profile: ${CENOTOO_PROFILE}"
    if [ "$CENOTOO_PROFILE" = "small" ]; then
        cat <<'EOF'
    Kafka (ctrl+broker) x1  500m / 1024Mi req  (1 / 2Gi lim)
    Cassandra           x1  250m / 1Gi req     (1 / 2Gi lim), heap 512M
    Flink JobManager    x1  1 / 1024m req      (+ sql-gateway 250m / 512Mi)
    Flink TaskManager   x1  1 / 1536m req      (2 TaskManagers -> 1)
    Fits a ~13 GB node with roughly 5 GiB of headroom.
EOF
    else
        cat <<'EOF'
    Kafka (ctrl+broker) x1  1 / 2Gi req        (2 / 4Gi lim)
    Cassandra           x1  500m / 2Gi req     (2 / 4Gi lim), heap 1024M
    Flink JobManager    x1  1 / 2048m req      (+ sql-gateway 250m / 512Mi)
    Flink TaskManager   x2  2 / 4096m req
    Manifest defaults. Needs a ~26 GB node (32 GB recommended).
EOF
    fi
    echo ""
}

# ---- Patch helpers ---------------------------------------------------------
_cenotoo_profile_kubectl() {
    if [ "${CENOTOO_PROFILE_DRY_RUN:-0}" = "1" ]; then
        printf '  [dry-run] kubectl %s\n' "$*" >&2
        return 0
    fi
    kubectl "$@"
}

_cenotoo_profile_patch_cr() {
    local ns="$1" kind="$2" name="$3" patch="$4"
    if ! kubectl get "$kind" -n "$ns" "$name" &>/dev/null; then
        info "  $kind/$name not found — skipping"
        return 0
    fi
    _cenotoo_profile_kubectl patch "$kind" "$name" -n "$ns" --type=merge -p "$patch" >/dev/null
    ok "  $kind/$name -> $CENOTOO_PROFILE"
}

# Fold the profile into a FlinkDeployment manifest BEFORE it reaches the API.
# Patching the live CR after `kubectl apply` makes the operator reconcile twice
# (standard -> small); each cycle scales the JobManager Deployment to zero and
# deletes it, and the second cycle can burn the full ~297s deletion timeout.
# Returns 1 when kubectl cannot patch the file locally, so callers fall back.
cenotoo_profile_render_flink() {
    local src="$1" dst="$2" patch
    case "$CENOTOO_PROFILE" in
        small)
            patch='{"spec":{"jobManager":{"resource":{"cpu":"1","memory":"1024m"}},"taskManager":{"replicas":1,"resource":{"cpu":"1","memory":"1536m"}}}}' ;;
        standard)
            patch='{}' ;;
        *)
            return 1 ;;
    esac
    if [ "${CENOTOO_PROFILE_DRY_RUN:-0}" = "1" ]; then
        printf '  [dry-run] kubectl patch --local -f %s -p %s -o yaml > %s\n' \
            "$src" "$patch" "$dst" >&2
        cp "$src" "$dst" || return 1
        return 0
    fi
    if ! kubectl patch --local -f "$src" --type=merge -p "$patch" -o yaml \
        > "$dst" 2>/dev/null; then
        rm -f "$dst"
        return 1
    fi
    if [ ! -s "$dst" ]; then
        rm -f "$dst"
        return 1
    fi
    return 0
}

# One dual-role pool (controller + broker) holds every topic; see
# deploy/k8s/02-kafka/kafka-cluster.yaml. Strimzi node pool roles are immutable,
# so this name has to match the manifest exactly — tests/test_manifests.py
# asserts it instead of letting the profile silently become a no-op.
cenotoo_profile_apply_kafka() {
    local ns="${1:-${CENOTOO_NAMESPACE:-cenotoo}}"
    info "Applying Kafka resources for profile '$CENOTOO_PROFILE' ..."
    if [ "$CENOTOO_PROFILE" = "small" ]; then
        _cenotoo_profile_patch_cr "$ns" kafkanodepool cenotoo-dual-role \
            '{"spec":{"resources":{"requests":{"cpu":"500m","memory":"1Gi"},"limits":{"cpu":"1","memory":"2Gi"}}}}'
    else
        _cenotoo_profile_patch_cr "$ns" kafkanodepool cenotoo-dual-role \
            '{"spec":{"resources":{"requests":{"cpu":"1","memory":"2Gi"},"limits":{"cpu":"2","memory":"4Gi"}}}}'
    fi
}

cenotoo_profile_apply_cassandra() {
    local ns="${1:-${CENOTOO_NAMESPACE:-cenotoo}}"
    info "Applying Cassandra resources for profile '$CENOTOO_PROFILE' ..."
    if ! kubectl get statefulset -n "$ns" cenotoo-cassandra &>/dev/null; then
        info "  statefulset/cenotoo-cassandra not found — skipping"
        return 0
    fi
    local heap newsize cpu lim_cpu lim_mem
    if [ "$CENOTOO_PROFILE" = "small" ]; then
        heap="512M"; newsize="128M"; cpu="250m"; lim_cpu="1"; lim_mem="2Gi"
    else
        heap="1024M"; newsize="256M"; cpu="500m"; lim_cpu="2"; lim_mem="4Gi"
    fi
    # Heap MUST move with the container limit: 1024M heap in a 2Gi limit OOMs.
    _cenotoo_profile_kubectl set env statefulset/cenotoo-cassandra -n "$ns" \
        MAX_HEAP_SIZE="$heap" HEAP_NEWSIZE="$newsize" >/dev/null
    # Strategic merge (built-in type) so containers merge by name and the
    # env/image/ports/probes of the cassandra container survive.
    _cenotoo_profile_kubectl patch statefulset cenotoo-cassandra -n "$ns" \
        -p "{\"spec\":{\"template\":{\"spec\":{\"containers\":[{\"name\":\"cassandra\",\"resources\":{\"requests\":{\"cpu\":\"$cpu\",\"memory\":\"$([ "$CENOTOO_PROFILE" = small ] && echo 1Gi || echo 2Gi)\"},\"limits\":{\"cpu\":\"$lim_cpu\",\"memory\":\"$lim_mem\"}}}]}}}}" >/dev/null
    ok "  statefulset/cenotoo-cassandra -> $CENOTOO_PROFILE (heap $heap)"
}

cenotoo_profile_apply_flink() {
    local ns="${1:-${CENOTOO_NAMESPACE:-cenotoo}}"
    info "Applying Flink resources for profile '$CENOTOO_PROFILE' ..."
    # podTemplate is deliberately omitted from the patch: JSON merge patch
    # would replace the containers array wholesale and drop volumeMounts.
    if [ "$CENOTOO_PROFILE" = "small" ]; then
        _cenotoo_profile_patch_cr "$ns" flinkdeployment cenotoo-flink \
            '{"spec":{"jobManager":{"resource":{"cpu":"1","memory":"1024m"}},"taskManager":{"replicas":1,"resource":{"cpu":"1","memory":"1536m"}}}}'
    else
        _cenotoo_profile_patch_cr "$ns" flinkdeployment cenotoo-flink \
            '{"spec":{"jobManager":{"resource":{"cpu":"1","memory":"2048m"}},"taskManager":{"replicas":2,"resource":{"cpu":"2","memory":"4096m"}}}}'
    fi
}

cenotoo_profile_apply() {
    local what="${1:-all}"
    local ns="${2:-${CENOTOO_NAMESPACE:-cenotoo}}"
    cenotoo_profile_load
    # No early return for 'standard': the live resources may still carry 'small'
    # values from a previous run, and restoring them is what
    # `apply-profile.sh --profile standard` promises. Patching identical values
    # is a no-op, so a fresh install does not roll anything.
    case "$what" in
        kafka)     cenotoo_profile_apply_kafka "$ns" ;;
        cassandra) cenotoo_profile_apply_cassandra "$ns" ;;
        flink)     cenotoo_profile_apply_flink "$ns" ;;
        all)
            cenotoo_profile_apply_kafka "$ns"
            cenotoo_profile_apply_cassandra "$ns"
            cenotoo_profile_apply_flink "$ns"
            ;;
        *) fail "cenotoo_profile_apply: unknown target '$what' (kafka|cassandra|flink|all)" ;;
    esac
}

# ---- Fit check -------------------------------------------------------------
# Sum of container memory requests currently scheduled in the namespace.
cenotoo_profile_requests_mib() {
    local ns="$1" out total=0 q
    out="$(kubectl get pods -n "$ns" -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.resources.requests.memory}{"\n"}{end}{range .spec.initContainers[*]}{.resources.requests.memory}{"\n"}{end}{end}' 2>/dev/null || true)"
    while IFS= read -r q; do
        [ -z "$q" ] && continue
        total=$(( total + $(cenotoo_mem_mib "$q") ))
    done <<< "$out"
    echo "$total"
}

# Broker count vs replication factor. RF above the broker count makes topic
# creation fail (INVALID_REPLICATION_FACTOR) and leaves existing topics
# under-replicated — the failure mode of a cluster shrunk without touching its
# replication factors.
cenotoo_profile_check_kafka_topology() {
    local ns="${1:-${CENOTOO_NAMESPACE:-cenotoo}}"
    local brokers=0 replicas roles rf rows
    rows="$(kubectl get kafkanodepool -n "$ns" \
        -o jsonpath='{range .items[*]}{.spec.replicas}{" "}{.spec.roles}{"\n"}{end}' 2>/dev/null || true)"
    [ -z "$rows" ] && return 0
    while read -r replicas roles; do
        [ -z "${roles:-}" ] && continue
        case "$roles" in *broker*) brokers=$(( brokers + replicas )) ;; esac
    done <<< "$rows"
    rf="$(kubectl get kafka -n "$ns" \
        -o jsonpath='{.items[0].spec.kafka.config.default\.replication\.factor}' 2>/dev/null || true)"
    [ -z "$rf" ] && return 0
    if [ "$brokers" -lt "$rf" ]; then
        warn "  Kafka topology: ${brokers} broker(s) but default.replication.factor=${rf}."
        warn "  Topics cannot be created. Scale the dual-role pool to ${rf} replicas,"
        warn "  or set the replication factors to ${brokers}, before relying on this host."
        return 1
    fi
    ok "  Kafka topology: ${brokers} broker(s), default.replication.factor ${rf}"
    return 0
}

# Compare node allocatable memory against requests + Flink's not-yet-created
# pods, and check that Kafka can still satisfy its replication factors. Catches
# the "everything runs except Flink" state before a 300s wait.
cenotoo_profile_check_fit() {
    local ns="${1:-${CENOTOO_NAMESPACE:-cenotoo}}"
    local alloc_q alloc used planned=0 reserve=512 fit_rc=0

    cenotoo_profile_check_kafka_topology "$ns" || fit_rc=1

    alloc_q="$(kubectl get node -o jsonpath='{.items[0].status.allocatable.memory}' 2>/dev/null || true)"
    [ -z "$alloc_q" ] && { warn "Could not read node allocatable memory — skipping fit check"; return "$fit_rc"; }
    alloc="$(cenotoo_mem_mib "$alloc_q")"
    used="$(cenotoo_profile_requests_mib "$ns")"

    if ! kubectl get pods -n "$ns" -l "app=cenotoo-flink,component=jobmanager" --no-headers 2>/dev/null | grep -q .; then
        if [ "$CENOTOO_PROFILE" = "small" ]; then planned=$(( planned + 1024 + 512 ))
        else planned=$(( planned + 2048 + 512 )); fi
    fi
    if ! kubectl get pods -n "$ns" -l "app=cenotoo-flink,component=taskmanager" --no-headers 2>/dev/null | grep -q .; then
        if [ "$CENOTOO_PROFILE" = "small" ]; then planned=$(( planned + 1536 ))
        else planned=$(( planned + 4096 + 4096 )); fi
    fi

    local need=$(( used + planned + reserve ))
    echo "  Memory: allocatable ${alloc} MiB | requested ${used} MiB | Flink pending ${planned} MiB"
    if [ "$need" -gt "$alloc" ]; then
        warn "  Profile '$CENOTOO_PROFILE' does NOT fit: needs ~${need} MiB, node has ${alloc} MiB."
        warn "  Resize the node, or use the small profile: scripts/apply-profile.sh --profile small"
        return 1
    fi
    if [ "$fit_rc" -eq 0 ]; then
        ok "  Profile '$CENOTOO_PROFILE' fits: ~${need} MiB of ${alloc} MiB (${reserve} MiB reserve)"
    fi
    return "$fit_rc"
}
