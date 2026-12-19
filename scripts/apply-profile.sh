#!/usr/bin/env bash
# =============================================================================
# apply-profile.sh — Apply a resource profile to a running Cenotoo cluster
# =============================================================================
# Lowers (or restores) memory requests for Kafka, Cassandra and Flink so the
# stack fits a smaller node. Safe to run against a live cluster: Strimzi and
# the Flink operator roll the affected pods, Cassandra restarts once.
#
# Usage:
#   sudo ./scripts/apply-profile.sh --profile small     # shrink to ~13 GB host
#   sudo ./scripts/apply-profile.sh --profile standard  # restore manifest values
#   sudo ./scripts/apply-profile.sh --check             # report only, no changes
#   sudo ./scripts/apply-profile.sh                     # auto-detect from node RAM
#   sudo ./scripts/apply-profile.sh --profile small --dry-run
#
# Exit codes: 0 ok, 1 error, 2 profile or Kafka topology does not fit the node.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
NAMESPACE="${CENOTOO_NAMESPACE:-cenotoo}"

# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/profile.sh"

PROFILE_ARG=""
CHECK_ONLY=false
DRY_RUN=false

while [ $# -gt 0 ]; do
    case "$1" in
        --profile|-p) PROFILE_ARG="${2:-}"; shift ;;
        --profile=*)  PROFILE_ARG="${1#*=}" ;;
        --check)      CHECK_ONLY=true ;;
        --dry-run)    DRY_RUN=true ;;
        -h|--help)
            sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *) fail "Unknown option: $1 (try --help)" ;;
    esac
    shift
done

if [ -n "$PROFILE_ARG" ]; then
    export CENOTOO_PROFILE="$PROFILE_ARG"
fi
if [ "$DRY_RUN" = "true" ]; then
    export CENOTOO_PROFILE_DRY_RUN=1
fi

# Neither --profile, nor CENOTOO_PROFILE/PROFILE, nor .install.conf names a
# profile? Guess from node allocatable memory rather than silently assuming
# 'standard' on a host that cannot possibly run it.
if [ -z "$PROFILE_ARG" ] && [ -z "${CENOTOO_PROFILE:-}" ] && [ -z "${PROFILE:-}" ] \
   && ! grep -qE '^PROFILE=' "${CONF_FILE:-$PROJECT_DIR/.install.conf}" 2>/dev/null; then
    if detected="$(cenotoo_profile_detect)"; then
        export CENOTOO_PROFILE="$detected"
        info "No profile configured — detected '$detected' from node allocatable memory"
    fi
fi

cenotoo_profile_load
cenotoo_profile_print

if ! kubectl get ns "$NAMESPACE" &>/dev/null; then
    fail "Namespace '$NAMESPACE' not found — nothing to patch (run 07-deploy-cenotoo.sh first)"
fi

FIT_RC=0
cenotoo_profile_check_fit "$NAMESPACE" || FIT_RC=$?

if [ "$CHECK_ONLY" = "true" ]; then
    info "--check specified — no changes made"
    exit "$FIT_RC"
fi

cenotoo_profile_apply all "$NAMESPACE"

echo ""
info "Rollout in progress — pods are recreated to pick up the new requests:"
echo "  Kafka      : single dual-role pod, recreated once (~1 min without Kafka)"
echo "  Cassandra  : single replica, fully restarts (~2-3 min incl. readiness)"
echo "  Flink      : JobManager + TaskManagers are recreated by the operator"
echo ""
watch_cmd="kubectl get pods -n $NAMESPACE -w"
info "Watch with: $watch_cmd"

echo ""
cenotoo_profile_check_fit "$NAMESPACE" || true
info "Done. Re-run 11-deploy-flink-jobs.sh (or install.sh --resume) to continue."
