#!/usr/bin/env bash
# =============================================================================
# scripts/install.sh — Cenotoo guided installer
# -----------------------------------------------------------------------------
# Top-level interactive orchestrator that wraps the existing 01-..-24- scripts.
# Designed for clean Ubuntu 22.04 / 24.04 hosts (e.g. a fresh GCP VM).
#
# Flow:
#   1. Preflight    — OS / sudo / CPU / RAM / disk / dependencies
#   2. Configure    — interactive questionnaire (or load from .install.conf)
#   3. Plan         — print exactly what will run, ask to confirm
#   4. Install      — run scripts in order, with idempotent behavior
#   5. Summary      — credentials, URLs, next steps
#
# Idempotent: safe to re-run. Each underlying script detects existing state.
#
# Usage:
#   sudo ./scripts/install.sh                  # full guided flow
#   sudo ./scripts/install.sh --plan-only      # show plan and exit
#   sudo ./scripts/install.sh --resume         # use saved .install.conf, no prompts
#   sudo ./scripts/install.sh --uninstall      # remove cenotoo namespace + manifests
#   sudo ./scripts/install.sh --no-monitoring  # force-skip monitoring
#   sudo ./scripts/install.sh --profile small  # force small profile (auto below 26 GB)
#   sudo ./scripts/install.sh --help
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/ui.sh
source "$SCRIPT_DIR/lib/ui.sh"

# ---- Paths ----------------------------------------------------------------
CONF_FILE="$PROJECT_DIR/.install.conf"
STATE_FILE="$PROJECT_DIR/.install.state"
SECRETS_OUT_DIR="$PROJECT_DIR/.secrets"
SECRETS_OUT_FILE="$SECRETS_OUT_DIR/credentials.txt"
LOG_FILE="$PROJECT_DIR/.install.log"

# ---- Defaults / minimums --------------------------------------------------
MIN_CPU=2
MIN_RAM_MB=11000           # small profile floor (~13 GB node)
MIN_DISK_GB=20
STANDARD_RAM_MB=26000      # standard profile floor (~32 GB node)
PROFILE=""

# ---- Admin account --------------------------------------------------------
# The admin username is asked for during configuration (default: cenotoo).
# It is never assumed silently: the seeded PostgreSQL row, .secrets/credentials.txt
# and every test script must agree on it, or each authenticated call returns 401.
DEFAULT_ADMIN_USERNAME="cenotoo"
ADMIN_USERNAME="${ADMIN_USERNAME:-}"
# Remember what the caller passed explicitly: `source "$CONF_FILE"` below
# overwrites these variables, so without a snapshot `ADMIN_USERNAME=x --resume`
# silently loses to the saved value (and the documented override becomes a lie).
ADMIN_USERNAME_CLI="${ADMIN_USERNAME:-}"
ADMIN_PASSWORD_CLI="${ADMIN_PASSWORD:-}"

# Rewrite the saved ADMIN_USERNAME when the resolved value differs, so an
# aborted --resume does not re-prompt and a changed name is not reverted.
persist_admin_username() {
    [ -f "$CONF_FILE" ] || return 0
    grep -q '^ADMIN_USERNAME=' "$CONF_FILE" 2>/dev/null || return 0
    if ! grep -qx "ADMIN_USERNAME=\"$ADMIN_USERNAME\"" "$CONF_FILE" 2>/dev/null; then
        sed -i "s|^ADMIN_USERNAME=.*|ADMIN_USERNAME=\"$ADMIN_USERNAME\"|" "$CONF_FILE" 2>/dev/null || true
        info "Updated ADMIN_USERNAME in $CONF_FILE"
    fi
}

# ---- Argument parsing -----------------------------------------------------
MODE="install"
RESUME=false
PLAN_ONLY=false
FORCE_NO_MONITORING=false
PROFILE_ARG=""
FORCE_RERUN=false

usage() {
    cat <<EOF
Cenotoo guided installer

Usage:  sudo $0 [options]

Options:
  --plan-only        Print the install plan and exit (no changes made).
  --resume           Use the saved .install.conf and skip steps already
                     marked complete in .install.state.
  --force            Re-run every step even if marked complete in
                     .install.state. Useful after editing scripts.
  --uninstall        Remove the cenotoo namespace and its manifests.
  --no-monitoring    Skip the Prometheus + Grafana stack.
  -h, --help         Show this help and exit.

Admin account:
  You are asked for the Cenotoo admin username (default: cenotoo) and the
  admin password. install.sh seeds that account into PostgreSQL before the
  API is deployed; both values are written to .secrets/credentials.txt.

Files written:
  .install.conf      Saved configuration (re-used by --resume).
  .install.state     Per-step completion markers (--resume skips done steps).
  .secrets/credentials.txt   Generated passwords/secrets (chmod 600).
  .install.log       Combined install log.

TLS exposure (ingress-tls mode):
  After infra completes, install.sh prompts for the public base domain
  and ACME contact address (if not already answered), persists them via
  scripts/set-domain.sh (deploy/k8s/cenotoo.env), then runs
  09-expose-api.sh --non-interactive. --resume reuses saved answers
  but prompts for any missing domain/contact values instead of failing.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --plan-only)     PLAN_ONLY=true ;;
        --resume)        RESUME=true ;;
        --force)         FORCE_RERUN=true ;;
        --uninstall)     MODE="uninstall" ;;
        --no-monitoring) FORCE_NO_MONITORING=true ;;
        --profile)       PROFILE_ARG="${2:-}"; shift ;;
        --profile=*)     PROFILE_ARG="${1#*=}" ;;
        -h|--help)       usage; exit 0 ;;
        *) fail "Unknown option: $1 (try --help)" ;;
    esac
    shift
done

is_done() {
    [ -f "$STATE_FILE" ] && grep -qFx "$1" "$STATE_FILE"
}
mark_done() {
    mkdir -p "$(dirname "$STATE_FILE")"
    touch "$STATE_FILE"
    chmod 600 "$STATE_FILE" 2>/dev/null || true
    if ! grep -qFx "$1" "$STATE_FILE" 2>/dev/null; then
        echo "$1" >> "$STATE_FILE"
    fi
}

# saved_secret <KEY> — read a value persisted by a previous run.
saved_secret() {
    [ -f "$CONF_FILE" ] || return 0
    grep -m1 "^$1=" "$CONF_FILE" 2>/dev/null | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//' || true
}

# unmark_done <script>... — forget that these steps already ran.
# Regenerating a secret without re-running the step that applies it leaves the
# cluster holding the previous value while the config and credentials files
# describe the new one: every login then fails and nothing in the output says
# why. Rotating a secret therefore has to invalidate the steps below.
unmark_done() {
    [ -f "$STATE_FILE" ] || return 0
    local script tmp
    tmp="$(mktemp)"
    for script in "$@"; do
        grep -vxF "$script" "$STATE_FILE" > "$tmp" || true
        cat "$tmp" > "$STATE_FILE"
    done
    rm -f "$tmp"
}

# ---- Admin username helpers ----------------------------------------------
is_valid_admin_username() {
    case "$1" in
        ""|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    [ "${#1}" -le 32 ]
}

# Last known admin username: credentials file first (it reflects what was
# actually seeded), then .install.conf.
saved_admin_username() {
    local v=""
    if [ -r "$SECRETS_OUT_FILE" ]; then
        # Canonical spelling first; the bare alias is only what older files have.
        v="$(grep -m1 '^CENOTOO_ADMIN_USERNAME=' "$SECRETS_OUT_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"' || true)"
        [ -n "$v" ] || v="$(grep -m1 '^ADMIN_USERNAME=' "$SECRETS_OUT_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"' || true)"
    fi
    if [ -z "$v" ] && [ -r "$CONF_FILE" ]; then
        v="$(grep -m1 -E '^ADMIN_USERNAME=' "$CONF_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"' || true)"
    fi
    printf '%s' "$v"
}

# ---- Logging tee ----------------------------------------------------------
mkdir -p "$(dirname "$LOG_FILE")"
exec > >(tee -a "$LOG_FILE") 2>&1

banner "Cenotoo Installer"

# =============================================================================
# Uninstall path
# =============================================================================
if [ "$MODE" = "uninstall" ]; then
    require_root
    require_cmd kubectl
    export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

    warn "This will delete the 'cenotoo' namespace and all data."
    prompt_yesno CONFIRM "Are you sure?" "n"
    [ "$CONFIRM" = "true" ] || { info "Aborted."; exit 0; }

    kubectl delete namespace cenotoo --wait=false 2>/dev/null || true
    info "Namespace 'cenotoo' deletion requested."
    info "k3s itself was NOT removed. To wipe k3s entirely:"
    dimtext "  /usr/local/bin/k3s-uninstall.sh"
    exit 0
fi

# =============================================================================
# 1. PREFLIGHT
# =============================================================================
step 1 5 "Preflight checks"

require_root

# OS check (Ubuntu 22.04 / 24.04 supported, others warn)
if [ ! -f /etc/os-release ]; then
    fail "Cannot detect OS — /etc/os-release missing"
fi
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-unknown}"
OS_VERSION="${VERSION_ID:-unknown}"
case "$OS_ID:$OS_VERSION" in
    ubuntu:22.04|ubuntu:24.04) ok "OS: Ubuntu $OS_VERSION (supported)" ;;
    ubuntu:*)                  warn "OS: Ubuntu $OS_VERSION (untested but should work)" ;;
    debian:*)                  warn "OS: Debian $OS_VERSION (untested but should work)" ;;
    *)                         warn "OS: $OS_ID $OS_VERSION (not officially supported)" ;;
esac

# CPU
CPU_COUNT="$(nproc)"
if [ "$CPU_COUNT" -lt "$MIN_CPU" ]; then
    fail "CPU: $CPU_COUNT cores (minimum $MIN_CPU required)"
fi
ok "CPU: $CPU_COUNT cores"

# RAM
RAM_MB="$(awk '/^MemTotal:/ { printf "%d\n", $2/1024 }' /proc/meminfo)"
if [ "$RAM_MB" -lt "$MIN_RAM_MB" ]; then
    fail "RAM: ${RAM_MB} MB — too small. The small profile needs $((MIN_RAM_MB / 1024)) GB, the standard profile $((STANDARD_RAM_MB / 1024)) GB."
fi

if [ -z "$PROFILE_ARG" ] && [ -z "$PROFILE" ] && [ -f "$CONF_FILE" ]; then
    PROFILE="$(grep -E '^PROFILE=' "$CONF_FILE" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '"' || true)"
fi

if [ -n "$PROFILE_ARG" ]; then
    PROFILE="$PROFILE_ARG"
elif [ -z "$PROFILE" ]; then
    if [ "$RAM_MB" -lt "$STANDARD_RAM_MB" ]; then
        PROFILE="small"
    else
        PROFILE="standard"
    fi
fi

case "$PROFILE" in
    standard|small) ok "RAM: ${RAM_MB} MB (profile: $PROFILE)" ;;
    *) fail "Unknown profile '$PROFILE' (expected: standard|small)" ;;
esac
if [ "$PROFILE" = "small" ]; then
    warn "Profile 'small': reduced Flink/Kafka/Cassandra memory, 1 TaskManager, less JVM headroom."
fi

# Disk (root partition free space)
DISK_FREE_GB="$(df -BG --output=avail / | tail -1 | tr -dc '0-9')"
if [ "$DISK_FREE_GB" -lt "$MIN_DISK_GB" ]; then
    fail "Disk: ${DISK_FREE_GB} GB free on / (minimum $MIN_DISK_GB GB required)"
fi
ok "Disk: ${DISK_FREE_GB} GB free"

# Required commands (install missing ones from apt where possible).
# python3-bcrypt is needed by init-{cassandra,postgres}-schema.sh to hash
# the seeded admin password; without it the seed step silently no-ops
# and the admin account is never created.
APT_INSTALL=()
for cmd in curl openssl git python3; do
    if ! command -v "$cmd" &>/dev/null; then
        APT_INSTALL+=("$cmd")
    fi
done
if ! python3 -c 'import bcrypt' 2>/dev/null; then
    APT_INSTALL+=("python3-bcrypt")
fi
if [ "${#APT_INSTALL[@]}" -gt 0 ]; then
    info "Installing missing packages: ${APT_INSTALL[*]}"
    apt-get update -qq
    apt-get install -y "${APT_INSTALL[@]}"
fi
for cmd in curl openssl git python3; do require_cmd "$cmd"; done
if ! python3 -c 'import bcrypt' 2>/dev/null; then
    fail "python3-bcrypt is required to seed the admin user but could not be installed"
    fail "Install manually: sudo apt-get install python3-bcrypt"
    exit 1
fi
ok "Tooling: curl, openssl, git, python3, python3-bcrypt"

# Docker — required for building images
if ! command -v docker &>/dev/null; then
    warn "Docker not installed — installing via convenience script"
    curl -fsSL https://get.docker.com | sh
    systemctl enable --now docker
fi
ok "Docker: $(docker --version 2>/dev/null | head -1)"

# Detect external IP for later
EXTERNAL_IP="$(curl -s --max-time 3 ifconfig.me 2>/dev/null || echo '')"
if [ -n "$EXTERNAL_IP" ]; then
    ok "External IP: $EXTERNAL_IP"
else
    warn "Could not detect external IP (no internet?). Continuing."
fi

# =============================================================================
# 2. CONFIGURE
# =============================================================================
step 2 5 "Configuration"

if [ "$RESUME" = "true" ]; then
    if [ ! -f "$CONF_FILE" ]; then
        fail "--resume specified but $CONF_FILE not found. Run without --resume first."
    fi
    info "Loading saved configuration from $CONF_FILE"
    # shellcheck disable=SC1090
    source "$CONF_FILE"
    [ -n "$PROFILE_ARG" ] && PROFILE="$PROFILE_ARG"
    : "${RUN_FULL_TESTS:=false}"
    # An explicit ADMIN_USERNAME=.../ADMIN_PASSWORD=... on the command line
    # beats whatever the conf holds; the conf only fills what was not given.
    [ -n "$ADMIN_USERNAME_CLI" ] && ADMIN_USERNAME="$ADMIN_USERNAME_CLI"
    [ -n "$ADMIN_PASSWORD_CLI" ] && ADMIN_PASSWORD="$ADMIN_PASSWORD_CLI"
    [ -n "${ADMIN_USERNAME:-}" ] || ADMIN_USERNAME="$(saved_admin_username)"
    # Confs written before the username was asked for carry the placeholder
    # "nostradamus" — never propagate it into a new seed. An explicit override
    # of that name is honoured, since it is then a deliberate choice.
    if [ "${ADMIN_USERNAME:-}" = "nostradamus" ] && [ -z "$ADMIN_USERNAME_CLI" ]; then
        warn "Saved admin username is the legacy placeholder 'nostradamus' — ignoring it."
        ADMIN_USERNAME=""
    fi
    ok "Configuration loaded"
else
    # ---- Exposure model ---------------------------------------------------
    prompt_choice EXPOSE_CHOICE "How should services be exposed publicly?" \
        "NodePort + GCP firewall (simplest — no domain needed)" \
        "Ingress + TLS via Let's Encrypt (requires domain pointed at this VM)"

    if [ "$EXPOSE_CHOICE" = "1" ]; then
        EXPOSE_MODE="nodeport"
        DOMAIN=""
        TLS_EMAIL=""
    else
        EXPOSE_MODE="ingress-tls"
        if [ -z "$EXTERNAL_IP" ]; then
            warn "No external IP detected — TLS via Let's Encrypt requires a public IP."
            prompt_yesno CONT "Continue anyway?" "n"
            [ "$CONT" = "true" ] || exit 1
        fi
        prompt DOMAIN "Domain name (e.g. cenotoo.example.com):" ""
        while [ -z "$DOMAIN" ]; do
            warn "Domain is required for ingress-tls mode."
            prompt DOMAIN "Domain name:" ""
        done
        prompt TLS_EMAIL "Email for Let's Encrypt notifications:" ""
        while [ -z "$TLS_EMAIL" ]; do
            warn "Email is required by Let's Encrypt."
            prompt TLS_EMAIL "Email for Let's Encrypt:" ""
        done
    fi

    # ---- Secrets (hybrid: auto-generate, allow override) ------------------
    # A previous run's secrets are already written into the cluster: k8s
    # Secrets, the Cassandra and PostgreSQL credentials, and the bcrypt hash in
    # the users table. Minting new ones while the steps that apply them are
    # marked complete — as this script used to do on every non-resume run —
    # produces a credentials file that matches nothing. So reuse is the
    # default and rotation is an explicit request.
    if [ -f "$CONF_FILE" ] && [ -n "$(saved_secret JWT_SECRET)" ]; then
        echo ""
        warn "Existing secrets found in $CONF_FILE (they are already applied to this cluster)."
        prompt_yesno ROTATE_SECRETS "Generate NEW secrets? Rotates JWT/API keys, Cassandra + PostgreSQL passwords and the admin password" "n"
    else
        ROTATE_SECRETS=true
    fi

    if [ "$ROTATE_SECRETS" = "true" ]; then
        echo ""
        info "Secret generation — press Enter to auto-generate, or paste a value."
        echo ""
        prompt_secret JWT_SECRET           "JWT signing secret"          "auto"
        prompt_secret API_KEY_SECRET       "API key signing secret"      "auto"
        prompt_secret CASSANDRA_PASSWORD   "Cassandra superuser password" "auto"
        prompt_secret POSTGRES_PASSWORD    "PostgreSQL password"          "auto"
        prompt_secret ADMIN_PASSWORD       "Cenotoo admin user password"  "auto"
        # The new values only reach the cluster if the steps that apply them
        # run again; --resume/step markers would otherwise skip every one.
        unmark_done configure-secrets.sh 24-deploy-postgres.sh \
                    init-postgres-schema.sh 07-deploy-cenotoo.sh \
                    init-cassandra-schema.sh 08-deploy-api.sh
    else
        JWT_SECRET="$(saved_secret JWT_SECRET)"
        API_KEY_SECRET="$(saved_secret API_KEY_SECRET)"
        CASSANDRA_PASSWORD="$(saved_secret CASSANDRA_PASSWORD)"
        POSTGRES_PASSWORD="$(saved_secret POSTGRES_PASSWORD)"
        ADMIN_PASSWORD="$(saved_secret ADMIN_PASSWORD)"
        ok "Reusing the stored secrets — the running cluster is left as it is."
        if [ -z "$ADMIN_PASSWORD" ]; then
            warn "No ADMIN_PASSWORD stored in $CONF_FILE — needed to seed the admin account."
            prompt_secret ADMIN_PASSWORD "Cenotoo admin user password" "auto"
        fi
    fi

    # ---- Admin account ---------------------------------------------------
    # Asked explicitly: this name is seeded into PostgreSQL, written to
    # .secrets/credentials.txt and reused by the test runner. Only asked when
    # the operator did not already supply it — an unconditional new prompt
    # would consume a line from any scripted answer stream.
    if [ -n "$ADMIN_USERNAME_CLI" ]; then
        info "Admin account — using '$ADMIN_USERNAME' from the environment."
    else
        echo ""
        info "Admin account — the superadmin seeded into PostgreSQL."
        prompt ADMIN_USERNAME "Cenotoo admin username" "${ADMIN_USERNAME:-$DEFAULT_ADMIN_USERNAME}"
        while ! is_valid_admin_username "$ADMIN_USERNAME"; do
            warn "Username must be 1-32 characters of A-Z a-z 0-9 . _ -"
            prompt ADMIN_USERNAME "Cenotoo admin username" "$DEFAULT_ADMIN_USERNAME"
        done
    fi

    # ---- Optional components ---------------------------------------------
    echo ""
    if [ "$FORCE_NO_MONITORING" = "true" ]; then
        INSTALL_MONITORING=false
        info "Monitoring: skipped (--no-monitoring)"
    else
        DEFAULT_MONITORING="y"
        [ "$PROFILE" = "small" ] && DEFAULT_MONITORING="n"
        prompt_yesno INSTALL_MONITORING "Install Prometheus + Grafana monitoring stack? (~2 GB RAM)" "$DEFAULT_MONITORING"
    fi
    prompt_yesno INSTALL_MQTT      "Install MQTT bridge (Mosquitto)?" "y"
    prompt_yesno INSTALL_COAP      "Install CoAP bridge?"             "y"
    prompt_yesno INSTALL_FLINK_JOBS "Install Flink stream-processing jobs?" "y"

    # Dashboard requires external repo
    DEFAULT_DASHBOARD="y"
    if [ ! -d "$PROJECT_DIR/../cenotoo-dashboard" ]; then
        DEFAULT_DASHBOARD="n"
    fi
    prompt_yesno INSTALL_DASHBOARD "Install web dashboard? (requires ../cenotoo-dashboard checkout)" "$DEFAULT_DASHBOARD"

    # Post-install verification: smoke-test always runs (read-only); the full
    # suite is opt-in because it produces test data in real keyspaces/topics.
    prompt_yesno RUN_FULL_TESTS "Run full test suite after install? (smoke test always runs)" "y"

    # ---- Persist config ---------------------------------------------------
    umask 077
    cat > "$CONF_FILE" <<EOF
# Cenotoo install configuration — generated $(date -u +%Y-%m-%dT%H:%M:%SZ)
# Re-use with: sudo ./scripts/install.sh --resume
EXPOSE_MODE="$EXPOSE_MODE"
DOMAIN="$DOMAIN"
TLS_EMAIL="$TLS_EMAIL"
JWT_SECRET="$JWT_SECRET"
API_KEY_SECRET="$API_KEY_SECRET"
CASSANDRA_PASSWORD="$CASSANDRA_PASSWORD"
POSTGRES_PASSWORD="$POSTGRES_PASSWORD"
ADMIN_USERNAME="$ADMIN_USERNAME"
ADMIN_PASSWORD="$ADMIN_PASSWORD"
PROFILE="$PROFILE"
INSTALL_MONITORING=$INSTALL_MONITORING
INSTALL_MQTT=$INSTALL_MQTT
INSTALL_COAP=$INSTALL_COAP
INSTALL_FLINK_JOBS=$INSTALL_FLINK_JOBS
INSTALL_DASHBOARD=$INSTALL_DASHBOARD
RUN_FULL_TESTS=$RUN_FULL_TESTS
EOF
    chmod 600 "$CONF_FILE"
    ok "Configuration saved to $CONF_FILE (chmod 600)"
fi

if [ -z "${ADMIN_USERNAME:-}" ]; then
    ADMIN_USERNAME="$(saved_admin_username)"
    if [ "$ADMIN_USERNAME" = "nostradamus" ]; then
        ADMIN_USERNAME=""
    fi
fi
if [ -z "${ADMIN_USERNAME:-}" ]; then
    if [ -t 0 ]; then
        warn "No admin username configured — asking now."
        prompt ADMIN_USERNAME "Cenotoo admin username" "$DEFAULT_ADMIN_USERNAME"
        while ! is_valid_admin_username "$ADMIN_USERNAME"; do
            warn "Username must be 1-32 characters of A-Z a-z 0-9 . _ -"
            prompt ADMIN_USERNAME "Cenotoo admin username" "$DEFAULT_ADMIN_USERNAME"
        done
    else
        fail "No admin username configured. Set ADMIN_USERNAME=<name> and re-run."
    fi
fi
if ! is_valid_admin_username "${ADMIN_USERNAME:-}"; then
    fail "Invalid admin username '${ADMIN_USERNAME:-<unset>}' (1-32 chars of A-Z a-z 0-9 . _ -)"
fi
if [ -z "${ADMIN_PASSWORD:-}" ]; then
    fail "No admin password configured. Set ADMIN_PASSWORD=<password> or re-run without --resume."
fi
# Keep .install.conf in step with the name we resolved (a --resume that
# changed it, or a conf written before the prompt existed).
persist_admin_username

# =============================================================================
# 3. PLAN
# =============================================================================
step 3 5 "Plan"

PLAN=()
PLAN+=("01-install-k3s.sh                  → k3s + Helm + kubectl")
PLAN+=("02-install-cert-manager.sh         → cert-manager (TLS certificates)")
PLAN+=("03-install-strimzi-operator.sh     → Kafka operator")
PLAN+=("04-install-k8ssandra-operator.sh   → Cassandra operator (if present)")
PLAN+=("05-install-flink-operator.sh       → Flink operator")
[ "$INSTALL_MONITORING" = "true" ] && \
PLAN+=("06-install-monitoring.sh           → Prometheus + Grafana")
PLAN+=("configure-secrets.sh               → write K8s Secret manifests")
PLAN+=("07-deploy-cenotoo.sh               → namespace + Kafka + Cassandra + consumers + API")
[ "$PROFILE" = "small" ] && \
PLAN+=("  (profile: small)                  → lowered Kafka/Cassandra/Flink memory requests")
PLAN+=("24-deploy-postgres.sh              → PostgreSQL metadata store")
PLAN+=("init-postgres-schema.sh            → metadata schema + admin user '$ADMIN_USERNAME'")
PLAN+=("08-deploy-api.sh                   → REST API")
[ "$INSTALL_MQTT" = "true" ] && \
PLAN+=("12-deploy-mqtt-bridge.sh           → Mosquitto + MQTT bridge")
[ "$INSTALL_COAP" = "true" ] && \
PLAN+=("22-deploy-coap-bridge.sh           → CoAP bridge")
[ "$INSTALL_DASHBOARD" = "true" ] && \
PLAN+=("10-deploy-dashboard.sh             → Web dashboard")
[ "$INSTALL_FLINK_JOBS" = "true" ] && \
PLAN+=("11-deploy-flink-jobs.sh            → Flink SQL gateway + jobs")
[ "$EXPOSE_MODE" = "ingress-tls" ] && \
PLAN+=("set-domain.sh + 09-expose-api.sh --non-interactive → TLS for $DOMAIN")

echo -e "  ${BOLD}Steps to execute (in order):${RESET}"
for entry in "${PLAN[@]}"; do
    echo -e "    ${DIM}•${RESET} $entry"
done
echo ""
echo -e "  ${BOLD}Configuration:${RESET}"
echo -e "    Exposure mode : ${BOLD}$EXPOSE_MODE${RESET}"
echo -e "    Profile       : ${BOLD}$PROFILE${RESET}"
[ -n "$DOMAIN" ]      && echo -e "    Domain        : ${BOLD}$DOMAIN${RESET}"
[ -n "$TLS_EMAIL" ]   && echo -e "    LE email      : ${BOLD}$TLS_EMAIL${RESET}"
echo -e "    Monitoring    : $INSTALL_MONITORING"
echo -e "    MQTT bridge   : $INSTALL_MQTT"
echo -e "    CoAP bridge   : $INSTALL_COAP"
echo -e "    Flink jobs    : $INSTALL_FLINK_JOBS"
echo -e "    Dashboard     : $INSTALL_DASHBOARD"
echo ""

if [ "$PLAN_ONLY" = "true" ]; then
    info "--plan-only specified — exiting without making changes."
    exit 0
fi

prompt_yesno PROCEED "Proceed with installation?" "y"
[ "$PROCEED" = "true" ] || { info "Aborted."; exit 0; }

# =============================================================================
# 4. INSTALL
# =============================================================================
step 4 5 "Installation"

run_step() {
    local script="$1"
    local label="${2:-$script}"
    local path="$SCRIPT_DIR/$script"
    if [ ! -x "$path" ]; then
        if [ -f "$path" ]; then
            chmod +x "$path"
        else
            warn "Script not found: $script — skipping"
            return 0
        fi
    fi
    if [ "$FORCE_RERUN" != "true" ] && is_done "$script"; then
        hr
        info "→ $label"
        dimtext "  already completed (use --force to re-run)"
        hr
        return 0
    fi
    hr
    info "→ $label"
    hr
    if ! "$path"; then
        fail "Step failed: $label  (see $LOG_FILE)"
    fi
    mark_done "$script"
}

# ---- Infra operators ------------------------------------------------------
run_step "01-install-k3s.sh"               "Install k3s"
run_step "02-install-cert-manager.sh"      "Install cert-manager"
run_step "03-install-strimzi-operator.sh"  "Install Strimzi (Kafka operator)"

# K8ssandra is optional/legacy in some setups — skip cleanly if missing
if [ -x "$SCRIPT_DIR/04-install-k8ssandra-operator.sh" ]; then
    run_step "04-install-k8ssandra-operator.sh" "Install K8ssandra (Cassandra operator)"
fi

run_step "05-install-flink-operator.sh"    "Install Flink operator"

if [ "$INSTALL_MONITORING" = "true" ]; then
    run_step "06-install-monitoring.sh"    "Install Prometheus + Grafana"
fi

# ---- Secrets --------------------------------------------------------------
hr
info "\u2192 Configure secrets (non-interactive \u2014 values from .install.conf)"
hr
# Guard: regenerating secrets while Cassandra PVC holds an old system_auth
# password creates a 3-way split (file vs k8s secret vs DB). If a Cassandra
# data PVC already exists, the DB password survives and must be aligned via
# ALTER ROLE in 07-deploy-cenotoo.sh - never by writing a new random secret.
if kubectl get pvc -n cenotoo data-cenotoo-cassandra-0 &>/dev/null; then
    warn "Existing Cassandra data PVC found - reusing password from .install.conf (do not regenerate)."
    info "If you want a fresh password, delete the PVC first: kubectl -n cenotoo delete pvc data-cenotoo-cassandra-0"
fi
export CENOTOO_JWT_SECRET="$JWT_SECRET"
export CENOTOO_PROFILE="$PROFILE"
export CENOTOO_API_KEY_SECRET="$API_KEY_SECRET"
export CENOTOO_CASSANDRA_PASSWORD="$CASSANDRA_PASSWORD"
export CENOTOO_POSTGRES_PASSWORD="$POSTGRES_PASSWORD"
# Pipe empty input so configure-secrets.sh accepts the env-provided defaults
if ! "$SCRIPT_DIR/configure-secrets.sh" </dev/null; then
    fail "configure-secrets.sh failed (see $LOG_FILE)"
fi

# 07-deploy-cenotoo.sh demands EVERY *.yaml.example has a matching *.yaml,
# including mqtt-credentials.yaml — but that file is owned by 12-deploy-mqtt-bridge.sh.
# Pre-create a placeholder so the deploy preflight passes; 12 will overwrite it
# with real credentials when the MQTT bridge is installed.
SECRETS_DIR="$PROJECT_DIR/deploy/k8s/01-secrets"
if [ -f "$SECRETS_DIR/mqtt-credentials.yaml.example" ] && \
   [ ! -f "$SECRETS_DIR/mqtt-credentials.yaml" ]; then
    info "Pre-creating placeholder mqtt-credentials.yaml (will be overwritten by MQTT deploy)"
    PLACEHOLDER_USER=$(printf '%s' "placeholder" | base64 -w0 2>/dev/null || printf '%s' "placeholder" | base64)
    PLACEHOLDER_PASS=$(printf '%s' "placeholder-replace-me" | base64 -w0 2>/dev/null || printf '%s' "placeholder-replace-me" | base64)
    cat > "$SECRETS_DIR/mqtt-credentials.yaml" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: cenotoo-mqtt-credentials
  labels:
    app.kubernetes.io/component: mqtt-broker
    app.kubernetes.io/part-of: cenotoo
type: Opaque
data:
  username: $PLACEHOLDER_USER
  password: $PLACEHOLDER_PASS
EOF
    chmod 600 "$SECRETS_DIR/mqtt-credentials.yaml"
fi

# ---- Build images BEFORE deploying so pods don't crash-loop on missing image
hr
info "→ Build local Docker images"
hr
if ! "$SCRIPT_DIR/build-images.sh"; then
    warn "build-images.sh exited non-zero — some images may be missing"
fi

# CENOTOO_ADMIN_USERNAME/PASSWORD were exported in the configuration step, so
# 07-deploy-cenotoo.sh -> init-cassandra-schema.sh finds them instead of
# prompting (we run under tee, so stdin is not a TTY and a read would hang).

# Exported only now, immediately before the scripts that read them
# (configure-secrets.sh, init-*-schema.sh, build-images.sh, the test runner) so
# the admin password is not in the environment of every earlier child process.
export CENOTOO_ADMIN_USERNAME="$ADMIN_USERNAME"
export CENOTOO_ADMIN_PASSWORD="$ADMIN_PASSWORD"
export CENOTOO_ORG_NAME="${CENOTOO_ORG_NAME:-cenotoo}"
# Makes smoke-test.sh fail instead of warn when it cannot verify the login —
# "pods are up" must not pass an install whose admin account does not work.
export CENOTOO_REQUIRE_ADMIN=1

# ---- Deploy core ----------------------------------------------------------
run_step "07-deploy-cenotoo.sh"   "Deploy Cenotoo core (Kafka, Cassandra, consumers)"
run_step "24-deploy-postgres.sh"  "Deploy PostgreSQL metadata store"
# The API reads users from PostgreSQL only, and neither postgres/init.sql nor
# the API's startup path inserts a user. Without this step the users table is
# empty and every authenticated call — including the whole test suite — 401s.
# Deliberately NOT run_step: the upsert is idempotent, and skipping it is how
# the users table kept a hash that no longer matched the configured password.
hr
info "→ Seed PostgreSQL schema + admin user"
hr
if ! "$SCRIPT_DIR/init-postgres-schema.sh"; then
    fail "Step failed: Seed PostgreSQL schema + admin user  (see $LOG_FILE)"
fi
mark_done "init-postgres-schema.sh"
run_step "08-deploy-api.sh"       "Deploy REST API"

# ---- Optional bridges -----------------------------------------------------
if [ "$INSTALL_MQTT" = "true" ]; then
    run_step "12-deploy-mqtt-bridge.sh" "Deploy MQTT bridge"
fi

if [ "$INSTALL_COAP" = "true" ]; then
    run_step "22-deploy-coap-bridge.sh" "Deploy CoAP bridge"
fi

if [ "$INSTALL_DASHBOARD" = "true" ]; then
    if [ -d "$PROJECT_DIR/../cenotoo-dashboard" ]; then
        run_step "10-deploy-dashboard.sh" "Deploy web dashboard"
    else
        warn "Dashboard requested but ../cenotoo-dashboard not found — skipping"
    fi
fi

if [ "$INSTALL_FLINK_JOBS" = "true" ]; then
    run_step "11-deploy-flink-jobs.sh" "Deploy Flink jobs"
fi

# ---- Public exposure (TLS) ------------------------------------------------
# Task 12 contract: ensure domain/contact AFTER infra, persist via the
# set-domain.sh CLI (Task 4), then chain 09-expose-api.sh --non-interactive
# (Task 9). --resume tolerates a missing domain config by prompting here
# instead of failing. Only domain/contact are echoed — never secrets.
if [ "$EXPOSE_MODE" = "ingress-tls" ]; then
    hr
    info "→ Public TLS exposure (domain config + ingress)"
    hr
    if [ -z "${DOMAIN:-}" ]; then
        prompt DOMAIN "Base domain for public endpoints (e.g. example.com):" ""
        while [ -z "$DOMAIN" ]; do
            warn "Domain is required for ingress-tls mode."
            prompt DOMAIN "Base domain for public endpoints:" ""
        done
    fi
    if [ -z "${TLS_EMAIL:-}" ]; then
        prompt TLS_EMAIL "Contact address for ACME registration:" ""
        while [ -z "$TLS_EMAIL" ]; do
            warn "Contact address is required by Let's Encrypt."
            prompt TLS_EMAIL "Contact address for ACME registration:" ""
        done
    fi
    if ! bash "$SCRIPT_DIR/set-domain.sh" --domain "$DOMAIN" --email "$TLS_EMAIL" --yes; then
        fail "set-domain.sh failed to persist the domain config (see $LOG_FILE)"
    fi
    if ! bash "$SCRIPT_DIR/09-expose-api.sh" --non-interactive; then
        warn "09-expose-api.sh --non-interactive exited non-zero — re-run it manually once DNS validates."
    fi
fi

# =============================================================================
# 4b. POST-INSTALL VERIFICATION
# =============================================================================
hr
info "→ Post-install verification"
hr

SMOKE_RESULT="skipped"
SUITE_RESULT="skipped"

if [ -x "$SCRIPT_DIR/smoke-test.sh" ]; then
    if "$SCRIPT_DIR/smoke-test.sh" cenotoo cenotoo; then
        SMOKE_RESULT="passed"
        ok "Smoke test passed"
    else
        SMOKE_RESULT="failed"
        warn "Smoke test reported failures — see output above"
    fi
else
    warn "smoke-test.sh not found — skipping"
fi

if [ "${RUN_FULL_TESTS:-false}" = "true" ] && [ -x "$SCRIPT_DIR/run-all-tests.sh" ]; then
    info "Running full test suite (this may take several minutes)…"
    if CENOTOO_ADMIN_USERNAME="$ADMIN_USERNAME" \
       CENOTOO_ADMIN_PASSWORD="$ADMIN_PASSWORD" \
       "$SCRIPT_DIR/run-all-tests.sh" cenotoo cenotoo; then
        SUITE_RESULT="passed"
        ok "Full test suite passed"
    else
        SUITE_RESULT="failed"
        warn "Full test suite reported failures — see output above"
    fi
fi

# =============================================================================
# 5. SUMMARY
# =============================================================================
step 5 5 "Summary"

# Persist credentials with restrictive permissions
mkdir -p "$SECRETS_OUT_DIR"
chmod 700 "$SECRETS_OUT_DIR"
umask 077
cat > "$SECRETS_OUT_FILE" <<EOF
# Cenotoo credentials — generated $(date -u +%Y-%m-%dT%H:%M:%SZ)
# KEEP THIS FILE PRIVATE. After saving to a password manager, delete it:
#   shred -u $SECRETS_OUT_FILE

JWT_SECRET=$JWT_SECRET
API_KEY_SECRET=$API_KEY_SECRET
CASSANDRA_PASSWORD=$CASSANDRA_PASSWORD
POSTGRES_PASSWORD=$POSTGRES_PASSWORD
# Single spelling per credential: every consumer reads the CENOTOO_ prefixed
# names (the test scripts derive their bare ADMIN_* locals from them). Writing
# both spellings made the file carry two copies of one secret, and the readers
# took whichever line came first.
CENOTOO_ADMIN_USERNAME=$ADMIN_USERNAME
CENOTOO_ADMIN_PASSWORD=$ADMIN_PASSWORD
EOF
chmod 600 "$SECRETS_OUT_FILE"

# URLs — query live Ingress resources rather than guessing from $DOMAIN.
# 09-expose-api.sh prompts for its own API/dashboard subdomains (e.g. api.<base>),
# so install.sh's bare $DOMAIN does not reflect the actual deployed hosts.
NODE_IP="${EXTERNAL_IP:-}"
[ -z "$NODE_IP" ] && NODE_IP="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || echo '<node-ip>')"

API_URL=""
DASH_URL=""
if [ "$EXPOSE_MODE" = "ingress-tls" ]; then
    API_HOST=$(kubectl get ingress -n cenotoo cenotoo-api -o jsonpath='{.spec.rules[0].host}' 2>/dev/null || echo "")
    DASH_HOST=$(kubectl get ingress -n cenotoo cenotoo-dashboard -o jsonpath='{.spec.rules[0].host}' 2>/dev/null || echo "")
    [ -n "$API_HOST" ] && API_URL="https://$API_HOST"
    [ -n "$DASH_HOST" ] && DASH_URL="https://$DASH_HOST"
fi
[ -z "$API_URL" ] && API_URL="http://$NODE_IP:30080"
[ -z "$DASH_URL" ] && DASH_URL="http://$NODE_IP:30081"
DOCS_URL="$API_URL/docs"

INSTALL_OK=true
if [ "$SMOKE_RESULT" = "failed" ] || [ "$SUITE_RESULT" = "failed" ]; then
    INSTALL_OK=false
fi

echo ""
if [ "$INSTALL_OK" = "true" ]; then
    BOX_TITLE="${GREEN}${BOLD}Cenotoo installed successfully${RESET}"
else
    BOX_TITLE="${YELLOW}${BOLD}Cenotoo deployed — verification FAILED${RESET}"
fi
box \
    "$BOX_TITLE" \
    "" \
    "API:       $API_URL" \
    "Docs:      $DOCS_URL" \
    "Dashboard: $DASH_URL" \
    "Admin:     $ADMIN_USERNAME / (see .secrets/credentials.txt)" \
    "" \
    "Smoke test: $SMOKE_RESULT" \
    "Full suite: $SUITE_RESULT"
echo ""

echo -e "  ${BOLD}Next steps${RESET}"
echo ""
echo -e "  1. ${BOLD}Verify the API:${RESET}"
echo -e "     curl $API_URL/health"
echo ""
echo -e "  2. ${BOLD}View your credentials:${RESET}"
echo -e "     sudo cat $SECRETS_OUT_FILE"
echo ""
echo -e "  3. ${BOLD}Watch the cluster:${RESET}"
echo -e "     kubectl get pods -n cenotoo -w"
echo ""
echo -e "  4. ${BOLD}Login & get a token:${RESET}"
echo -e "     curl -X POST $API_URL/api/v1/token \\"
echo -e "       -d 'username=${ADMIN_USERNAME}&password=<see-credentials-file>'"
echo ""
echo -e "  5. ${BOLD}Re-run tests anytime:${RESET}"
echo -e "     ${DIM}sudo $SCRIPT_DIR/smoke-test.sh${RESET}"
echo -e "     ${DIM}sudo CENOTOO_ADMIN_PASSWORD=\$ADMIN_PASSWORD $SCRIPT_DIR/run-all-tests.sh${RESET}"
echo ""

if [ "$EXPOSE_MODE" = "nodeport" ]; then
    echo -e "  ${YELLOW}Reminder:${RESET} on GCP, open the relevant ports in the VPC firewall:"
    echo -e "    ${DIM}gcloud compute firewall-rules create cenotoo-http \\${RESET}"
    echo -e "    ${DIM}  --rules=tcp:30080,tcp:30081 --target-tags=cenotoo \\${RESET}"
    echo -e "    ${DIM}  --source-ranges=0.0.0.0/0${RESET}"
    [ "$INSTALL_MQTT" = "true" ] && echo -e "    ${DIM}# MQTT: --rules=tcp:1883${RESET}"
    [ "$INSTALL_COAP" = "true" ] && echo -e "    ${DIM}# CoAP: --rules=udp:30683${RESET}"
    echo ""
fi

if [ "$EXPOSE_MODE" = "ingress-tls" ]; then
    echo -e "  ${BOLD}Change the domain later:${RESET}"
    echo -e "     ${DIM}sudo $SCRIPT_DIR/set-domain.sh --show${RESET}"
    echo -e "     ${DIM}sudo $SCRIPT_DIR/set-domain.sh --domain <base-domain> --email <ops@example.com> --apply${RESET}"
    echo ""
fi

echo -e "  ${DIM}Full log: $LOG_FILE${RESET}"
echo -e "  ${DIM}Re-run with the same answers: sudo $0 --resume${RESET}"
echo ""

# A red verification run is a failed install, not a footnote: callers (and CI)
# must not see exit 0 while every authenticated endpoint returns 401.
if [ "$INSTALL_OK" = "false" ]; then
    echo -e "  ${RED}Verification did not pass.${RESET}"
    echo -e "  ${DIM}Most common cause: the admin user was never seeded into PostgreSQL.${RESET}"
    echo -e "  ${DIM}  sudo ./scripts/init-postgres-schema.sh${RESET}"
    echo -e "  ${DIM}  sudo ./scripts/reset-admin.sh${RESET}"
    echo ""
    exit 1
fi
exit 0
