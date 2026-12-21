#!/usr/bin/env bash
# =============================================================================
# gen-init-sql.sh — Regenerate postgres/init.sql and its k8s ConfigMap
# =============================================================================
# init.sql is a frozen byte copy of postgres/migrations/0001_baseline.sql. It
# only runs on a fresh volume (docker-entrypoint-initdb.d); every later
# migration is applied by postgres/migrate.py. The ConfigMap embeds the same
# file for the k8s StatefulSet.
#
# Usage:
#   ./scripts/gen-init-sql.sh           # rewrite init.sql + ConfigMap
#   ./scripts/gen-init-sql.sh --check   # exit 1 if either is out of date
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BASELINE="$PROJECT_DIR/postgres/migrations/0001_baseline.sql"
INIT_SQL="$PROJECT_DIR/postgres/init.sql"
CONFIGMAP="$PROJECT_DIR/deploy/k8s/11-postgres/postgres-configmap.yaml"

info()  { printf '\033[1;34m[INFO]\033[0m  %s\n' "$*"; }
ok()    { printf '\033[1;32m[OK]\033[0m    %s\n' "$*"; }
fail()  { printf '\033[1;31m[FAIL]\033[0m  %s\n' "$*"; exit 1; }

render_configmap() {
    cat <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: cenotoo-postgres-init
  namespace: cenotoo
data:
  init.sql: |
EOF
    # Indent non-empty lines only: the YAML block scalar keeps blank lines
    # as-is, and trailing whitespace would make the file noisy in diffs.
    sed 's/^\(.\)/    \1/' "$BASELINE"
}

[ -f "$BASELINE" ] || fail "Baseline migration not found: $BASELINE"

case "${1:-}" in
    --check)
        cmp -s "$BASELINE" "$INIT_SQL" \
            || fail "postgres/init.sql differs from 0001_baseline.sql — run scripts/gen-init-sql.sh"
        render_configmap | cmp -s - "$CONFIGMAP" \
            || fail "postgres-configmap.yaml is out of date — run scripts/gen-init-sql.sh"
        ok "init.sql and postgres-configmap.yaml match 0001_baseline.sql"
        ;;
    "")
        cp "$BASELINE" "$INIT_SQL"
        render_configmap > "$CONFIGMAP"
        ok "Wrote $INIT_SQL"
        ok "Wrote $CONFIGMAP"
        ;;
    *)
        info "Usage: $0 [--check]"
        exit 2
        ;;
esac
