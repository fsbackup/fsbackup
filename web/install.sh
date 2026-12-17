#!/usr/bin/env bash
# web/install.sh — fsbackup web UI setup
# Run as root. Can be called standalone or from bin/fs-install.sh.
set -u
set -o pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info() { echo -e "${CYAN}-->${NC} $*"; }
ok()   { echo -e "${GREEN}ok${NC}  $*"; }
warn() { echo -e "${YELLOW}warn${NC} $*"; }
die()  { echo -e "${RED}err${NC}  $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root: sudo $0"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="$(dirname "$SCRIPT_DIR")"
CONF_DIR="/etc/fsbackup"
VENV="$SCRIPT_DIR/.venv"
ENV_FILE="$SCRIPT_DIR/.env"
UNIT_DST="/etc/systemd/system/fsbackup-web.service"

echo
echo "fsbackup web UI — setup"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo

# ---------------------------------------------------------------------------
# 1. Web user
# ---------------------------------------------------------------------------
read -rp "User that will run the web UI [fsbackup]: " WEB_USER
WEB_USER="${WEB_USER:-fsbackup}"
id "$WEB_USER" &>/dev/null || die "User '$WEB_USER' does not exist"
info "Web UI will run as: $WEB_USER"
echo

# ---------------------------------------------------------------------------
# 2. Group membership
# ---------------------------------------------------------------------------
for grp in fsbackup systemd-journal; do
    if getent group "$grp" &>/dev/null; then
        if id -nG "$WEB_USER" | grep -qw "$grp"; then
            ok "$WEB_USER already in $grp"
        else
            usermod -aG "$grp" "$WEB_USER"
            ok "Added $WEB_USER to $grp"
        fi
    fi
done

# ACL: write access to config dir (targets.yml editor)
setfacl -m "u:${WEB_USER}:rwx" "$CONF_DIR" 2>/dev/null && \
    ok "${CONF_DIR} write ACL set for ${WEB_USER}"
# Sticky bit so that write access can't be used to replace root-owned
# fsbackup.conf (sourced by root-run scripts) — see fs-install.sh / #105
chmod +t "$CONF_DIR"

# ACL: Prometheus textfile dir (NODEEXP_DIR from fsbackup.conf; the web UI
# reads the same key — see _resolve_prom_dir() in main.py)
NODEEXP_DIR="$(NODEEXP_DIR=""; . "${CONF_DIR}/fsbackup.conf" >/dev/null 2>&1; echo "${NODEEXP_DIR:-}")"
NODEEXP_DIR="${NODEEXP_DIR:-/var/lib/prometheus/node-exporter}"
setfacl -m "u:${WEB_USER}:rwx" "$NODEEXP_DIR" 2>/dev/null && \
    ok "${NODEEXP_DIR} ACL set for ${WEB_USER}"

# ACL: AWS credentials
setfacl -m "u:${WEB_USER}:x"  /var/lib/fsbackup           2>/dev/null || true
setfacl -m "u:${WEB_USER}:rx" /var/lib/fsbackup/.aws       2>/dev/null || true
setfacl -m "u:${WEB_USER}:r"  /var/lib/fsbackup/.aws/credentials \
                               /var/lib/fsbackup/.aws/config 2>/dev/null || \
    warn "AWS credentials not found — S3 page will not work until configured"
echo

# ---------------------------------------------------------------------------
# 3. Python venv
# ---------------------------------------------------------------------------
# A venv only works with the Python minor version it was built for: its
# python3 is a symlink to the system interpreter, but its packages live under
# lib/pythonX.Y/. After an OS upgrade moves python3 to a new minor version
# (e.g. 3.12 -> 3.14), the venv's python3 starts the new interpreter, which
# never looks in the old lib/python3.12/, so every import fails. Such a venv
# has to be rebuilt, not reused.
#
# venv_stale: prints why the venv at $VENV can't be reused and returns 0, or
# returns 1 (printing nothing) when it is fine.
venv_stale() {
    local built run
    if [[ ! -f "$VENV/pyvenv.cfg" ]]; then
        echo "no pyvenv.cfg"
        return 0
    fi
    if ! run=$("$VENV/bin/python3" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null); then
        echo "its python3 does not run"
        return 0
    fi
    # venv writes "version = 3.12.3"; virtualenv writes "version_info = 3.12.3.final.0"
    built=$(sed -nE 's/^version(_info)?[[:space:]]*=[[:space:]]*([0-9]+\.[0-9]+).*/\2/p' \
            "$VENV/pyvenv.cfg" | head -1)
    if [[ "$built" != "$run" ]]; then
        echo "built for Python ${built:-unknown}, its python3 is now Python ${run}"
        return 0
    fi
    return 1
}

if [[ ! -d "$VENV" ]]; then
    info "Creating Python venv..."
    python3 -m venv "$VENV" || die "python3-venv not available — apt install python3-venv"
elif reason=$(venv_stale); then
    warn "Rebuilding venv: ${reason}"
    python3 -m venv --clear "$VENV" || die "python3-venv not available — apt install python3-venv"
else
    ok "venv already exists"
fi
info "Installing Python dependencies..."
"$VENV/bin/pip" install -q --upgrade pip || warn "pip self-upgrade failed — continuing with the venv's pip"
"$VENV/bin/pip" install -q -r "$SCRIPT_DIR/requirements.txt" \
    || die "pip install -r requirements.txt failed — fix the error above and re-run"
ok "Dependencies installed"
echo

# ---------------------------------------------------------------------------
# 4. web/.env
# ---------------------------------------------------------------------------
if [[ -f "$ENV_FILE" ]]; then
    warn ".env already exists — skipping (delete it to regenerate)"
else
    info "Generating .env..."
    SECRET=$(python3 -c "import secrets; print(secrets.token_hex(32))")

    read -rp "Enable authentication? [Y/n]: " AUTH_ANSWER
    AUTH_ANSWER="${AUTH_ANSWER:-Y}"
    AUTH_PASSWORD_HASH=""
    if [[ "${AUTH_ANSWER,,}" != "n" ]]; then
        AUTH_ENABLED=true
        while true; do
            read -rsp "Set UI password: " UI_PASSWORD; echo
            [[ -n "$UI_PASSWORD" ]] && break
            warn "Password cannot be empty"
        done
        AUTH_PASSWORD_HASH=$("$VENV/bin/python3" -c \
            "import bcrypt, sys; print(bcrypt.hashpw(sys.argv[1].encode(), bcrypt.gensalt()).decode())" \
            "$UI_PASSWORD")
        ok "Password hash generated"
    else
        AUTH_ENABLED=false
        warn "Auth disabled — anyone on the network can access the UI"
    fi

    read -rp "Bind host [0.0.0.0]: " BIND_HOST; BIND_HOST="${BIND_HOST:-0.0.0.0}"
    read -rp "Bind port [8080]: "     BIND_PORT; BIND_PORT="${BIND_PORT:-8080}"

    # Pull values from fsbackup.conf if available
    _conf_val() { grep -E "^${1}=" "${CONF_DIR}/fsbackup.conf" 2>/dev/null \
                  | cut -d= -f2- | tr -d '"'"'" | head -1; }
    SNAPSHOT_ROOT="$(_conf_val SNAPSHOT_ROOT)"; SNAPSHOT_ROOT="${SNAPSHOT_ROOT:-/backup/snapshots}"
    S3_BUCKET="$(_conf_val S3_BUCKET)";         S3_BUCKET="${S3_BUCKET:-fsbackup-snapshots-SUFFIX}"

    cat > "$ENV_FILE" <<EOF
# fsbackup web UI configuration
HOST=$BIND_HOST
PORT=$BIND_PORT

AUTH_ENABLED=$AUTH_ENABLED
AUTH_PASSWORD_HASH=$AUTH_PASSWORD_HASH
SECRET_KEY=$SECRET

SNAPSHOT_ROOT=${SNAPSHOT_ROOT}
TARGETS_FILE=${CONF_DIR}/targets.yml

S3_BUCKET=${S3_BUCKET}
S3_PROFILE=fsbackup
S3_REGION=us-west-2
EOF
    chown "${WEB_USER}:${WEB_USER}" "$ENV_FILE" 2>/dev/null || true
    chmod 600 "$ENV_FILE"
    ok "Written: $ENV_FILE"
fi
echo

# ---------------------------------------------------------------------------
# 5. Systemd service
# ---------------------------------------------------------------------------
read -rp "Install and enable fsbackup-web.service? [Y/n]: " INSTALL_UNIT
INSTALL_UNIT="${INSTALL_UNIT:-Y}"

if [[ "${INSTALL_UNIT,,}" != "n" ]]; then
    cat > "$UNIT_DST" <<EOF
[Unit]
Description=fsbackup web UI
After=network.target

[Service]
Type=simple
User=$WEB_USER
Group=$WEB_USER
WorkingDirectory=$SCRIPT_DIR
ExecStart=$VENV/bin/python3 $SCRIPT_DIR/main.py
EnvironmentFile=$ENV_FILE
SyslogIdentifier=fsbackup-web
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now fsbackup-web.service
    ok "fsbackup-web.service enabled and started"
    systemctl status fsbackup-web.service --no-pager -l | head -10
else
    ok "Skipped — start manually: systemctl enable --now fsbackup-web.service"
fi

echo
echo -e "${GREEN}Web UI setup complete.${NC}"
