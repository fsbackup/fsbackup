#!/usr/bin/env bash
# fs-install.sh — fsbackup v2.0 bare-metal installer
# Run as root. Installs fsbackup to /opt/fsbackup, sets up user, ZFS
# permissions, systemd units, and optionally the web UI.
set -u
set -o pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info() { echo -e "${CYAN}-->${NC} $*"; }
ok()   { echo -e "${GREEN}ok${NC}  $*"; }
warn() { echo -e "${YELLOW}warn${NC} $*"; }
die()  { echo -e "${RED}err${NC}  $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root: sudo $0"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
INSTALL_DIR="/opt/fsbackup"
CONF_DIR="/etc/fsbackup"
STATE_DIR="/var/lib/fsbackup"
# Pre-#113 log location; migrated to LOG_DIR (from fsbackup.conf) in step 4.
OLD_LOG_DIR="${STATE_DIR}/log"
# Prometheus textfile dir when fsbackup.conf has no NODEEXP_DIR (the
# Debian/Ubuntu prometheus-node-exporter package's); resolved in step 4.
DEFAULT_NODEEXP_DIR="/var/lib/prometheus/node-exporter"
FSBACKUP_USER="fsbackup"
FSBACKUP_UID=993

echo
echo "fsbackup v2.0 — bare-metal installer"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo
echo "This script will:"
echo "  1. Install required packages"
echo "  2. Create the fsbackup system user (UID ${FSBACKUP_UID})"
echo "  3. Install scripts to ${INSTALL_DIR}"
echo "  4. Create config skeleton in ${CONF_DIR}, the log dir, and log rotation"
echo "  5. Set up ZFS delegation (zfs allow) and sudoers drop-ins"
echo "  6. Install and enable systemd units"
echo "  7. Apply schedule from fsbackup.conf"
echo "  8. Set up the web UI"
echo
read -rp "Continue? [y/N]: " CONFIRM
[[ "${CONFIRM,,}" == "y" ]] || { echo "Aborted."; exit 0; }
echo

# ---------------------------------------------------------------------------
# 1. Packages
# ---------------------------------------------------------------------------
info "Installing required packages..."
apt-get update -qq
apt-get install -y --no-install-recommends \
    rsync openssh-client jq zstd curl ca-certificates unzip \
    python3 python3-venv acl zfsutils-linux \
    || die "apt-get failed"
ok "Packages installed"

# AWS CLI v2 (not in Ubuntu 24.04 apt repos)
if ! command -v aws &>/dev/null; then
    info "Installing AWS CLI v2..."
    TMP_DIR="$(mktemp -d)"
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "${TMP_DIR}/awscliv2.zip"
    unzip -q "${TMP_DIR}/awscliv2.zip" -d "$TMP_DIR"
    "${TMP_DIR}/aws/install"
    rm -rf "$TMP_DIR"
    ok "AWS CLI v2 installed"
else
    ok "AWS CLI already installed: $(aws --version 2>&1)"
fi

# yq (go-based, not the python one)
if ! command -v yq &>/dev/null || ! yq --version 2>&1 | grep -q "mikefarah"; then
    info "Installing yq..."
    YQ_VERSION="4.50.1"
    curl -fsSL "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/yq_linux_amd64" \
        -o /usr/local/bin/yq && chmod +x /usr/local/bin/yq
    ok "yq installed"
else
    ok "yq already installed"
fi
echo

# ---------------------------------------------------------------------------
# 2. fsbackup user
# ---------------------------------------------------------------------------
info "Setting up fsbackup user..."
if id "$FSBACKUP_USER" &>/dev/null; then
    ok "User '${FSBACKUP_USER}' already exists"
else
    groupadd -r --gid "$FSBACKUP_UID" "$FSBACKUP_USER"
    useradd -r --uid "$FSBACKUP_UID" -g "$FSBACKUP_USER" \
        -d "$STATE_DIR" -s /bin/bash "$FSBACKUP_USER"
    ok "User '${FSBACKUP_USER}' created (UID ${FSBACKUP_UID})"
fi

# Groups
for grp in systemd-journal nodeexp_txt docker; do
    if getent group "$grp" &>/dev/null; then
        usermod -aG "$grp" "$FSBACKUP_USER"
        ok "Added ${FSBACKUP_USER} to ${grp}"
    fi
done
echo

# ---------------------------------------------------------------------------
# 3. Install scripts
# ---------------------------------------------------------------------------
info "Installing to ${INSTALL_DIR}..."
# .claude: agent worktrees (other branches' unreviewed code) never go to /opt.
rsync -a --delete \
    --exclude='.git' \
    --exclude='.claude' \
    --exclude='web/.venv' \
    --exclude='web/.env' \
    --exclude='conf/targets.yml' \
    "$REPO_DIR/" "$INSTALL_DIR/"
# Code is root-owned and not writable by fsbackup: fsbackup has NOPASSWD sudo
# on scripts in this tree (fs-provision.sh, fs-schedule-set.sh), so if it could
# edit them it could run anything as root (#105).
chown -R root:root "$INSTALL_DIR"
chmod -R go-w "$INSTALL_DIR"
chmod +x "$INSTALL_DIR"/bin/*.sh "$INSTALL_DIR"/utils/*.sh \
         "$INSTALL_DIR"/s3/*.sh 2>/dev/null || true
ok "Scripts installed"
echo

# ---------------------------------------------------------------------------
# 4. Config skeleton
# ---------------------------------------------------------------------------
info "Setting up ${CONF_DIR}..."
mkdir -p "$CONF_DIR" "$STATE_DIR/.ssh" "$STATE_DIR/.aws"
chown -R "${FSBACKUP_USER}:${FSBACKUP_USER}" "$STATE_DIR"

if [[ ! -f "${CONF_DIR}/fsbackup.conf" ]]; then
    cp "$INSTALL_DIR/conf/fsbackup.conf.example" "${CONF_DIR}/fsbackup.conf"
    warn "Created ${CONF_DIR}/fsbackup.conf from example — edit before first run"
else
    ok "${CONF_DIR}/fsbackup.conf already exists"
fi

if [[ ! -f "${CONF_DIR}/targets.yml" ]]; then
    cp "$INSTALL_DIR/conf/targets.yml.example" "${CONF_DIR}/targets.yml" 2>/dev/null || \
        warn "No targets.yml.example found — create ${CONF_DIR}/targets.yml manually"
else
    ok "${CONF_DIR}/targets.yml already exists"
fi

# ACL: fsbackup user can write config dir (targets.yml editor in web UI).
# Sticky bit: with dir write access fsbackup could otherwise replace the
# root-owned fsbackup.conf, which root-run scripts source (#105). With +t it
# can only rename over / delete files it owns (targets.yml).
setfacl -m "u:${FSBACKUP_USER}:rwx" "$CONF_DIR" 2>/dev/null || true
chmod +t "$CONF_DIR"

ok "Config skeleton ready"

# Prometheus textfile collector dir: NODEEXP_DIR from fsbackup.conf, or the
# Debian/Ubuntu package's directory. Validated like LOG_DIR below, since the
# owner and mode of whatever it names get changed here.
NODEEXP_DIR="$(NODEEXP_DIR=""; . "${CONF_DIR}/fsbackup.conf" >/dev/null 2>&1; echo "${NODEEXP_DIR:-$DEFAULT_NODEEXP_DIR}")"
NODEEXP_DIR="${NODEEXP_DIR%/}"
[[ "$NODEEXP_DIR" =~ ^/[A-Za-z0-9._/-]+$ && "$NODEEXP_DIR" != *..* ]] || \
    die "NODEEXP_DIR='${NODEEXP_DIR}' in ${CONF_DIR}/fsbackup.conf must be an absolute path of [A-Za-z0-9._/-]"
case "$NODEEXP_DIR" in
    /var|/var/lib|/var/log|/var/lib/prometheus|/etc|/opt|/tmp|/home|/root|/usr|/srv|"$STATE_DIR"|"$CONF_DIR")
        die "NODEEXP_DIR='${NODEEXP_DIR}' must be a dedicated directory (e.g. ${DEFAULT_NODEEXP_DIR}), not ${NODEEXP_DIR} itself" ;;
esac
# Root-owned, sticky: fsbackup (via the nodeexp_txt group, or the ACL where
# that group doesn't exist) can add files and replace its own, but can't
# delete or rename anyone else's. The packaged collectors (apt, smartmon,
# nvme) write here as root with `sponge`, which writes through a symlink at
# its output name, so without +t a group member could swap apt.prom for a
# link and have root overwrite any file. setfacl after chmod (chmod resets
# the ACL mask).
install -d -m 0755 "$NODEEXP_DIR" || die "cannot create ${NODEEXP_DIR}"
if getent group nodeexp_txt >/dev/null; then
    NODEEXP_GROUP="nodeexp_txt"; NODEEXP_MODE="3775"
else
    NODEEXP_GROUP="root";        NODEEXP_MODE="1755"
fi
chown "root:${NODEEXP_GROUP}" "$NODEEXP_DIR"
chmod "$NODEEXP_MODE" "$NODEEXP_DIR"
setfacl -m "u:${FSBACKUP_USER}:rwx" "$NODEEXP_DIR" 2>/dev/null || \
    warn "setfacl failed on ${NODEEXP_DIR}: ${FSBACKUP_USER} may not be able to write metrics"
# A package-owned dir (prometheus-node-exporter ships the default one):
# record the owner and mode with dpkg, so a reinstall doesn't put back
# root:root 0755.
if command -v dpkg-statoverride >/dev/null && dpkg -S "$NODEEXP_DIR" >/dev/null 2>&1; then
    if dpkg-statoverride --list "$NODEEXP_DIR" >/dev/null; then
        warn "dpkg-statoverride for ${NODEEXP_DIR} already set ($(dpkg-statoverride --list "$NODEEXP_DIR")); left as is"
    else
        dpkg-statoverride --add root "$NODEEXP_GROUP" "$NODEEXP_MODE" "$NODEEXP_DIR" || \
            warn "dpkg-statoverride failed for ${NODEEXP_DIR}"
    fi
fi
ok "Metrics dir: ${NODEEXP_DIR} (root:${NODEEXP_GROUP} ${NODEEXP_MODE})"

# Log dir: LOG_DIR from fsbackup.conf (default /var/log/fsbackup), owned by
# fsbackup, 0750. The web UI (fsbackup group) reads it.
LOG_DIR="$(LOG_DIR=""; . "${CONF_DIR}/fsbackup.conf" >/dev/null 2>&1; echo "${LOG_DIR:-/var/log/fsbackup}")"
LOG_DIR="${LOG_DIR%/}"
[[ "$LOG_DIR" =~ ^/[A-Za-z0-9._/-]+$ && "$LOG_DIR" != *..* ]] || \
    die "LOG_DIR='${LOG_DIR}' in ${CONF_DIR}/fsbackup.conf must be an absolute path of [A-Za-z0-9._/-]"
case "$LOG_DIR" in
    /var|/var/log|/var/lib|/etc|/opt|/tmp|/home|/root|/usr|/srv|"$STATE_DIR")
        die "LOG_DIR='${LOG_DIR}' must be a dedicated directory (e.g. /var/log/fsbackup), not ${LOG_DIR} itself" ;;
esac
install -d -o "$FSBACKUP_USER" -g "$FSBACKUP_USER" -m 0750 "$LOG_DIR" || die "cannot create ${LOG_DIR}"
ok "Log dir: ${LOG_DIR}"

# Migrate logs from the pre-#113 location: move everything (current, rotated,
# .gz, exit markers), then remove the old dir. No symlink is left behind.
# Idempotent; a file that already exists in LOG_DIR is never overwritten.
if [[ -d "$OLD_LOG_DIR" && ! -L "$OLD_LOG_DIR" && "$OLD_LOG_DIR" != "$LOG_DIR" ]]; then
    find "$OLD_LOG_DIR" -mindepth 1 -maxdepth 1 -exec mv -n -t "$LOG_DIR" -- {} +
    if rmdir "$OLD_LOG_DIR" 2>/dev/null; then
        ok "Moved logs from ${OLD_LOG_DIR} to ${LOG_DIR}"
    else
        warn "${OLD_LOG_DIR} not removed — these already exist in ${LOG_DIR}, merge them by hand:"
        ls -la "$OLD_LOG_DIR" >&2
    fi
fi

# Log rotation (/etc/logrotate.d/fsbackup), pointed at LOG_DIR.
# Staged outside /etc/logrotate.d so logrotate never reads a partial copy.
LOGROTATE_CONF="/etc/logrotate.d/fsbackup"
LOGROTATE_TMP="$(mktemp)"
sed "s#^/var/log/fsbackup/\*\.log #${LOG_DIR}/*.log #" \
    "$INSTALL_DIR/conf/logrotate.fsbackup" > "$LOGROTATE_TMP"
grep -qF "${LOG_DIR}/*.log {" "$LOGROTATE_TMP" || \
    warn "conf/logrotate.fsbackup has no '/var/log/fsbackup/*.log {' line — check ${LOGROTATE_CONF} by hand"
install -m 0644 -o root -g root "$LOGROTATE_TMP" "$LOGROTATE_CONF"
rm -f "$LOGROTATE_TMP"
if logrotate -d "$LOGROTATE_CONF" >/dev/null 2>&1; then
    ok "Log rotation installed: ${LOGROTATE_CONF}"
else
    warn "logrotate -d ${LOGROTATE_CONF} reported errors — check with: sudo logrotate -d ${LOGROTATE_CONF}"
fi
echo

# ---------------------------------------------------------------------------
# 5. ZFS delegation
# ---------------------------------------------------------------------------
info "Configuring ZFS delegation..."
SNAPSHOT_ROOT=""
[[ -f "${CONF_DIR}/fsbackup.conf" ]] && . "${CONF_DIR}/fsbackup.conf"
SNAPSHOT_ROOT="${SNAPSHOT_ROOT:-/backup/snapshots}"
ZFS_DATASET="${SNAPSHOT_ROOT#/}"   # e.g. backup/snapshots

if zfs list "$ZFS_DATASET" &>/dev/null; then
    zfs allow "$FSBACKUP_USER" create,snapshot,mount,destroy "$ZFS_DATASET"
    chown -R "${FSBACKUP_USER}:${FSBACKUP_USER}" "${SNAPSHOT_ROOT}"
    ok "zfs allow + chown on ${ZFS_DATASET} for ${FSBACKUP_USER}"
else
    warn "ZFS dataset '${ZFS_DATASET}' not found — create the pool first, then run:"
    warn "  sudo zfs allow ${FSBACKUP_USER} create,snapshot,mount,destroy ${ZFS_DATASET}"
    warn "  sudo chown -R ${FSBACKUP_USER}:${FSBACKUP_USER} ${SNAPSHOT_ROOT}"
fi

# Earlier versions wrote /etc/sudoers.d/fsbackup-zfs-destroy for the web UI's
# orphan delete: `zfs destroy -r <root>/*/*`. Orphan delete now goes through
# fs-target-rename.sh --delete (drop-in below), which validates the names.
# The old rule was broader (sudo's `*` also matches "/"), and sudo-rs, the
# default sudo on Ubuntu 26.04, rejects wildcards in arguments: it ignores the
# rule and prints a parse error on every sudo call. Remove it on re-runs.
# Never use wildcards in a sudoers drop-in's arguments; scope the rule to a
# script that validates its own arguments instead.
OLD_SUDOERS_FILE="/etc/sudoers.d/fsbackup-zfs-destroy"
if [[ -e "$OLD_SUDOERS_FILE" ]]; then
    rm -f "$OLD_SUDOERS_FILE"
    ok "obsolete sudoers drop-in removed: ${OLD_SUDOERS_FILE}"
fi

# sudoers drop-in: allow fsbackup to run fs-provision.sh as root so the runner
# can auto-provision datasets for newly added targets (dataset creation needs
# root: Linux ZFS does not honor delegated mounts via zfs allow).
SUDOERS_PROVISION_FILE="/etc/sudoers.d/fsbackup-provision"
# "" = no arguments allowed; the runner calls it bare (blocks --targets-file).
SUDOERS_PROVISION_LINE="${FSBACKUP_USER} ALL=(root) NOPASSWD: ${INSTALL_DIR}/bin/fs-provision.sh \"\""
echo "$SUDOERS_PROVISION_LINE" > "$SUDOERS_PROVISION_FILE"
chmod 0440 "$SUDOERS_PROVISION_FILE"
if visudo -c -f "$SUDOERS_PROVISION_FILE" &>/dev/null; then
    ok "sudoers drop-in written: ${SUDOERS_PROVISION_FILE}"
else
    warn "sudoers syntax check failed — removing ${SUDOERS_PROVISION_FILE}"
    rm -f "$SUDOERS_PROVISION_FILE"
fi

# sudoers drop-in: allow fsbackup to run fs-schedule-set.sh as root so the web
# UI can edit runner schedules (rewrites fsbackup.conf + applies timer drop-ins;
# the script validates its arguments itself).
SUDOERS_SCHEDULE_FILE="/etc/sudoers.d/fsbackup-schedule"
SUDOERS_SCHEDULE_LINE="${FSBACKUP_USER} ALL=(root) NOPASSWD: ${INSTALL_DIR}/bin/fs-schedule-set.sh"
echo "$SUDOERS_SCHEDULE_LINE" > "$SUDOERS_SCHEDULE_FILE"
chmod 0440 "$SUDOERS_SCHEDULE_FILE"
if visudo -c -f "$SUDOERS_SCHEDULE_FILE" &>/dev/null; then
    ok "sudoers drop-in written: ${SUDOERS_SCHEDULE_FILE}"
else
    warn "sudoers syntax check failed — removing ${SUDOERS_SCHEDULE_FILE}"
    rm -f "$SUDOERS_SCHEDULE_FILE"
fi

# sudoers drop-in: allow fsbackup to run fs-target-rename.sh as root for the
# web UI's Rename target action and orphan delete (zfs rename / destroy -r need
# root, even with zfs allow; the script validates its own arguments and stays
# within SNAPSHOT_ROOT/<class>/<id>).
SUDOERS_RENAME_FILE="/etc/sudoers.d/fsbackup-target-rename"
SUDOERS_RENAME_LINE="${FSBACKUP_USER} ALL=(root) NOPASSWD: ${INSTALL_DIR}/utils/fs-target-rename.sh"
echo "$SUDOERS_RENAME_LINE" > "$SUDOERS_RENAME_FILE"
chmod 0440 "$SUDOERS_RENAME_FILE"
if visudo -c -f "$SUDOERS_RENAME_FILE" &>/dev/null; then
    ok "sudoers drop-in written: ${SUDOERS_RENAME_FILE}"
else
    warn "sudoers syntax check failed — removing ${SUDOERS_RENAME_FILE}"
    rm -f "$SUDOERS_RENAME_FILE"
fi
echo

# ---------------------------------------------------------------------------
# 6. Systemd units
# ---------------------------------------------------------------------------
info "Installing systemd units..."
UNIT_SRC="$INSTALL_DIR/systemd"
UNIT_DST="/etc/systemd/system"

for f in "$UNIT_SRC"/*.service "$UNIT_SRC"/*.timer; do
    [[ -f "$f" ]] || continue
    cp "$f" "$UNIT_DST/"
done
ok "Units copied to ${UNIT_DST}"

systemctl daemon-reload

# Enable and start per-class runner timers (daily/weekly/monthly)
. "${CONF_DIR}/fsbackup.conf"
for class in class1 class2 class3; do
    for type in daily weekly monthly; do
        var="${class^^}_${type^^}_SCHEDULE"
        if [[ -n "${!var:-}" ]]; then
            unit="fsbackup-runner-${type}@${class}.timer"
            systemctl enable "$unit" 2>/dev/null && ok "Enabled: ${unit}"
        fi
    done
done

# Doctor timers (one per class)
for class in class1 class2 class3; do
    systemctl enable "fsbackup-doctor@${class}.timer" 2>/dev/null && \
        ok "Enabled: fsbackup-doctor@${class}.timer"
done

# Other timers
for unit in fsbackup-retention.timer fsbackup-s3-export.timer fsbackup-scrub.timer fsbackup-logrotate-metric.timer fsbackup-zpool-metric.timer; do
    systemctl enable "$unit" 2>/dev/null && ok "Enabled: ${unit}"
done
echo

# ---------------------------------------------------------------------------
# 7. Apply schedule
# ---------------------------------------------------------------------------
info "Applying schedule from fsbackup.conf..."
"$INSTALL_DIR/bin/fs-schedule-apply.sh"
echo

# ---------------------------------------------------------------------------
# 8. Web UI
# ---------------------------------------------------------------------------
read -rp "Set up the web UI now? [Y/n]: " SETUP_WEB
SETUP_WEB="${SETUP_WEB:-Y}"
if [[ "${SETUP_WEB,,}" == "y" ]]; then
    bash "$INSTALL_DIR/web/install.sh"
fi

echo
echo -e "${GREEN}Installation complete.${NC}"
echo
echo "Next steps:"
echo "  1. Edit ${CONF_DIR}/fsbackup.conf  — set SNAPSHOT_ROOT, schedules, S3 bucket"
echo "  2. Edit ${CONF_DIR}/targets.yml    — define your backup targets"
echo "  3. Run: sudo /opt/fsbackup/bin/fs-provision.sh  — create ZFS datasets"
echo "  4. Run: sudo /opt/fsbackup/utils/fs-trust-host.sh <host>  — for each remote host"
echo "  5. Run: systemctl start fsbackup-runner-daily@class1  — test a backup"
echo "  6. Run: systemctl start fsbackup-web  — start the web UI"
