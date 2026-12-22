#!/usr/bin/env bash
# =============================================================================
# init-postgres-schema.sh — Initialize PostgreSQL schema and seed initial data
# =============================================================================
# Applies the idempotent postgres/init.sql directly with psql inside the
# running cenotoo-postgres pod, then seeds the initial organization and
# admin user.
#
# Safe to re-run — all SQL statements use IF NOT EXISTS / ON CONFLICT DO NOTHING.
# The init.sql is also auto-applied on first pod boot via the
# cenotoo-postgres-init ConfigMap mounted at /docker-entrypoint-initdb.d.
# Run this script on existing clusters to ensure schema is up to date.
#
# Usage:
#   sudo ./scripts/init-postgres-schema.sh
#   CENOTOO_NAMESPACE=cenotoo ./scripts/init-postgres-schema.sh
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
NAMESPACE="${CENOTOO_NAMESPACE:-cenotoo}"
PG_POD="${PG_POD:-cenotoo-postgres-0}"
PG_TIMEOUT="${PG_TIMEOUT:-120}"
INIT_SQL="$PROJECT_DIR/postgres/init.sql"

export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

info()  { printf '\033[1;34m[INFO]\033[0m  %s\n' "$*"; }
ok()    { printf '\033[1;32m[OK]\033[0m    %s\n' "$*"; }
warn()  { printf '\033[1;33m[WARN]\033[0m  %s\n' "$*"; }
fail()  { printf '\033[1;31m[FAIL]\033[0m  %s\n' "$*"; exit 1; }

# ---------------------------------------------------------------------------
# run_psql_cmd <sql> — run a single SQL command and return output
# ---------------------------------------------------------------------------
run_psql_cmd() {
    echo "$1" | kubectl exec -i -n "$NAMESPACE" "$PG_POD" -- \
        psql -U "$PG_USER" -d "$PG_DB" --no-password -t -A 2>/dev/null || echo ""
}

# ---------------------------------------------------------------------------
# run_psql — pipe stdin to psql inside the postgres pod (stops on first error)
# ---------------------------------------------------------------------------
run_psql() {
    kubectl exec -i -n "$NAMESPACE" "$PG_POD" -- \
        psql -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$PG_DB" --no-password
}

# ---------------------------------------------------------------------------
# wait_for_pg — poll pg_isready until responsive
# ---------------------------------------------------------------------------
wait_for_pg() {
    local elapsed=0
    info "Waiting for PostgreSQL to be responsive on $PG_POD ..."
    while [ "$elapsed" -lt "$PG_TIMEOUT" ]; do
        if kubectl exec -n "$NAMESPACE" "$PG_POD" -- \
                pg_isready -U "$PG_USER" &>/dev/null; then
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    fail "PostgreSQL not responsive on $PG_POD within ${PG_TIMEOUT}s"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
info "Initializing PostgreSQL schema (namespace=$NAMESPACE, pod=$PG_POD)"

# Resolve credentials from the k8s secret
PG_USER=$(kubectl get secret cenotoo-postgres-credentials -n "$NAMESPACE" \
    -o jsonpath='{.data.username}' 2>/dev/null | base64 -d 2>/dev/null || echo "cenotoo")
PG_DB=$(kubectl get secret cenotoo-postgres-credentials -n "$NAMESPACE" \
    -o jsonpath='{.data.database}' 2>/dev/null | base64 -d 2>/dev/null || echo "cenotoo")

info "Using database: $PG_DB, user: $PG_USER"

# Verify pod exists
kubectl get pod "$PG_POD" -n "$NAMESPACE" &>/dev/null \
    || fail "Pod $PG_POD not found in namespace $NAMESPACE — run 24-deploy-postgres.sh first"

wait_for_pg
ok "PostgreSQL is responsive"

# Verify init.sql exists locally
[ -f "$INIT_SQL" ] || fail "Schema file not found: $INIT_SQL"
info "Applying schema from $INIT_SQL ..."

run_psql < "$INIT_SQL" || fail "Schema apply failed: $INIT_SQL"
ok "Schema applied"

# ---------------------------------------------------------------------------
# Verify all expected tables exist
# ---------------------------------------------------------------------------
info "Verifying tables ..."
EXPECTED=(
    "organization"
    "project"
    "collection"
    "api_keys"
    "users"
    "user_projects"
    "revoked_tokens"
    "flink_jobs"
    "device"
    "device_shadow"
    "rules"
    "api_key_organizations"
    "api_key_projects"
    "api_key_audit"
)

for tbl in "${EXPECTED[@]}"; do
    EXISTS=$(run_psql_cmd \
        "SELECT to_regclass('public.${tbl}') IS NOT NULL;")
    if [ "$EXISTS" = "t" ]; then
        ok "Verified: $tbl"
    else
        fail "Missing table: $tbl"
    fi
done

# ---------------------------------------------------------------------------
# Seed organization
# ---------------------------------------------------------------------------
ORG_ID="00000000-0000-0000-0000-000000000001"
info "Seeding organization ..."

EXISTING_ORG=$(run_psql_cmd \
    "SELECT COUNT(*) FROM organization WHERE id = '${ORG_ID}'::uuid;")

if [ "${EXISTING_ORG:-0}" -gt 0 ]; then
    ok "Organization already exists — skipping"
else
    # install.sh calls this script with a piped stdin, so a prompt here would
    # hang or abort the step. Default the name and only ask for a real TTY.
    ORG_NAME="${CENOTOO_ORG_NAME:-cenotoo}"
    if [ -t 0 ]; then
        echo ""
        info "No organization found. Set up the organization."
        echo ""
        printf "  Organization name [%s]: " "$ORG_NAME"
        read -r _org_input
        ORG_NAME="${_org_input:-$ORG_NAME}"
    else
        info "No organization found — using '$ORG_NAME' (CENOTOO_ORG_NAME)"
    fi
    ESCAPED_ORG="${ORG_NAME//\'/\'\'}"

    run_psql_cmd "
INSERT INTO organization (id, organization_name, description, tags, creation_date)
VALUES ('${ORG_ID}'::uuid, '${ESCAPED_ORG}', '', ARRAY[]::TEXT[], NOW())
ON CONFLICT (id) DO NOTHING;
" >/dev/null

    ORG_SEEDED=$(run_psql_cmd "SELECT COUNT(*) FROM organization WHERE id = '${ORG_ID}'::uuid;")
    case "${ORG_SEEDED:-}" in
        1|[2-9]*) ok "Organization ready: $ORG_NAME" ;;
        *) fail "Organization ${ORG_ID} is missing after the INSERT — a different org already uses the name '$ORG_NAME'" ;;
    esac
fi

# ---------------------------------------------------------------------------
# Seed admin user
# ---------------------------------------------------------------------------
info "Seeding admin user ..."

# Keyed on the username that was asked for, not on "the table has a user".
# Gating on any-existing-user meant a database holding the legacy
# 'nostradamus' row silently skipped the account the operator requested, the
# installer reported success, and every authenticated call kept returning 401.
# See init-cassandra-schema.sh for the stdin rationale: this script also runs
# under install.sh -> tee, so honor env vars or fail cleanly rather than
# hanging in an interactive read loop.
ADMIN_USER="${CENOTOO_ADMIN_USERNAME:-}"
ADMIN_PASS="${CENOTOO_ADMIN_PASSWORD:-}"

if [ -z "$ADMIN_USER" ] || [ -z "$ADMIN_PASS" ]; then
    if [ ! -t 0 ]; then
        fail "No TTY and CENOTOO_ADMIN_USERNAME/CENOTOO_ADMIN_PASSWORD not set"
        fail "Set both env vars before running this script in non-interactive mode"
        exit 1
    fi
    echo ""
    info "Create the superadmin account."
    echo ""

    if [ -z "$ADMIN_USER" ]; then
        # No hard-coded default: the caller (install.sh) asks for it, and this
        # name must match .secrets/credentials.txt and the tests.
        while [ -z "$ADMIN_USER" ]; do
            printf "  Admin username: "
            read -r ADMIN_USER
            [ -z "$ADMIN_USER" ] && warn "Username cannot be empty"
        done
    fi

    while [ -z "$ADMIN_PASS" ]; do
        printf "  Admin password: "
        read -rs ADMIN_PASS
        echo ""
        [ -z "$ADMIN_PASS" ] && warn "Password cannot be empty"
    done
else
    info "Using admin credentials from CENOTOO_ADMIN_USERNAME/PASSWORD env vars"
fi

ADMIN_UUID=$(python3 -c "import uuid; print(uuid.uuid4())" 2>/dev/null || true)
HASHED=$(python3 -c "
import bcrypt, sys
h = bcrypt.hashpw(sys.argv[1].encode(), bcrypt.gensalt()).decode()
print(h)
" "$ADMIN_PASS" 2>/dev/null || true)

if [ -z "$HASHED" ] || [ -z "$ADMIN_UUID" ]; then
    # Falling through here used to leave an empty users table while the script
    # printed success, so every authenticated call 401'd later.
    warn "Cannot seed admin user '$ADMIN_USER': python3-bcrypt is required to hash the password"
    fail "Install it (sudo apt-get install python3-bcrypt) and re-run this script"
fi

ESCAPED_HASH="${HASHED//\'/\'\'}"
ESCAPED_USER="${ADMIN_USER//\'/\'\'}"
# Upsert rather than insert-or-ignore: install.sh regenerates the admin
# password on a non-resume re-run, and DO NOTHING left the old hash in place
# while the new password was written to disk — an account nobody can log into.
run_psql_cmd "
INSERT INTO users (id, organization_id, username, password, role, creation_date)
VALUES ('${ADMIN_UUID}'::uuid, '${ORG_ID}'::uuid, '${ESCAPED_USER}', '${ESCAPED_HASH}', 'superadmin', NOW())
ON CONFLICT (username) DO UPDATE
    SET password = EXCLUDED.password,
        organization_id = EXCLUDED.organization_id,
        role = 'superadmin';
" >/dev/null

# Verify the row instead of trusting the INSERT: run_psql_cmd discards psql's
# stderr, so a rejected write was indistinguishable from success. A non-numeric
# result must fail closed — `[ t -lt 1 ]` returns 2 and would take the else.
SEEDED=$(run_psql_cmd "SELECT COUNT(*) FROM users WHERE username = '${ESCAPED_USER}';")
case "${SEEDED:-}" in
    1|[2-9]*) : ;;
    *) fail "Admin user '$ADMIN_USER' was not created (see: kubectl -n cenotoo logs statefulset/cenotoo-postgres)" ;;
esac

LEGACY=$(run_psql_cmd "SELECT COUNT(*) FROM users WHERE username = 'nostradamus' AND username <> '${ESCAPED_USER}';")
case "${LEGACY:-}" in
    0|"") : ;;
    *) warn "A legacy 'nostradamus' account also exists. Remove it with:"
       warn "  kubectl -n ${NAMESPACE} exec ${PG_POD} -- psql -U ${PG_USER} -d ${PG_DB} -c \"DELETE FROM users WHERE username='nostradamus'\"" ;;
esac

ok "Admin user ready: $ADMIN_USER (role: superadmin)"

echo ""
ok "PostgreSQL schema initialization complete"
