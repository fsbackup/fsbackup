#!/usr/bin/env bash
# fs-mosquitto-prebackup.sh — runs ON the Mosquitto host (as root, from
# mosquitto-prebackup.timer) shortly before fsbackup's nightly pull.
#
# Mosquitto's persistence file (mosquitto.db: retained messages, persistent
# sessions, queued messages) is rewritten on every autosave as a new file with
# mode 0600, so a chmod or ACL on it is gone by the next save and the backup
# user cannot read it. Mosquitto has no export command: the file is the
# backup. It is written to a temp file and renamed into place, so a copy of it
# is always consistent. This script:
#
#   1. copies $DB_FILE to a temp file in $EXPORT_DIR (keeping its mtime, so
#      the copy shows when Mosquitto last saved)
#   2. checks that the copy starts with Mosquitto's persistence header, so an
#      empty or foreign file never replaces a good copy
#   3. renames it to $EXPORT_DIR/mosquitto.db (mode 0640, group
#      $EXPORT_GROUP); the fsbackup target's source is $EXPORT_DIR
#   4. writes mosquitto_prebackup.prom for the node-exporter textfile collector
#
# On failure the previous copy is left in place; alert on
# mosquitto_prebackup_last_success == 0.
#
# Restore: stop Mosquitto, copy mosquitto.db into its persistence_location
# (owned by the broker's user, mode 0600), start Mosquitto.
#
# Every setting below can be overridden from the environment (e.g. a systemd
# drop-in with Environment=DB_FILE=/var/lib/mosquitto/mosquitto.db).
#
# Exit codes: 0 ok, 1 already running, 2 bad config, 3 persistence file not
# found, 4 export dir problem, 5 copy failed, 6 not a Mosquitto persistence
# file, 7 could not move the copy into place.

set -u
set -o pipefail

# ---- CONFIG ----
: "${DB_FILE:=/docker/volumes/mosquitto/data/mosquitto.db}"
: "${EXPORT_DIR:=/exports/mosquitto}"
: "${EXPORT_GROUP:=backup}"
: "${NODEEXP_DIR:=/var/lib/prometheus/node-exporter}"
: "${LOCKFILE:=/run/fs-mosquitto-prebackup.lock}"

TAG="mosquitto-prebackup"
METRIC_PREFIX="mosquitto_prebackup"
METRIC_FILE="${NODEEXP_DIR%/}/${METRIC_PREFIX}.prom"
METRIC_GROUP="nodeexp_txt"
EXPORT_FILE="${EXPORT_DIR%/}/mosquitto.db"
# First 15 bytes of every Mosquitto persistence file: 00 B5 00 "mosquitto db"
DB_MAGIC="00b5006d6f7371756974746f206462"

say()  { echo "[$TAG] $*"; }
warn() { echo "[$TAG] ERROR $*" >&2; }

# ---- LOCK ----
# /run, not world-writable /run/lock: another user could create and hold the
# lock file there and make every run skip itself. umask 077 also keeps the
# temp copy private until it is chmod'ed below.
umask 077
exec 9>"$LOCKFILE" || { warn "cannot open lock $LOCKFILE"; exit 1; }
flock -n 9 || { warn "copy already running"; exit 1; }

START_TS=$(date +%s.%N)
EXIT_CODE=1
SUCCESS=0
SIZE=0
SOURCE_MTIME=0
TMP=""

# Metrics are nice-to-have: a missing or unwritable textfile dir is reported
# but never changes the exit code.
write_metrics() {
    local end_ts duration tmp
    end_ts=$(date +%s.%N)
    duration=$(awk "BEGIN {print $end_ts - $START_TS}")

    if [[ ! -d "$NODEEXP_DIR" ]]; then
        warn "metrics not written: $NODEEXP_DIR does not exist"
        return 0
    fi
    # Temp file in the same dir so the mv is an atomic rename; the name does
    # not end in .prom, so the collector never reads it half-written.
    if ! tmp="$(mktemp "${NODEEXP_DIR%/}/.${METRIC_PREFIX}.prom.XXXXXX")"; then
        warn "metrics not written: cannot create temp file in $NODEEXP_DIR"
        return 0
    fi

    if ! cat >"$tmp" <<EOF
# HELP ${METRIC_PREFIX}_last_success Whether the last run produced a verified copy of the persistence file (1=yes,0=no)
# TYPE ${METRIC_PREFIX}_last_success gauge
${METRIC_PREFIX}_last_success $SUCCESS
# HELP ${METRIC_PREFIX}_last_exit_code Exit code of the last run
# TYPE ${METRIC_PREFIX}_last_exit_code gauge
${METRIC_PREFIX}_last_exit_code $EXIT_CODE
# HELP ${METRIC_PREFIX}_last_duration_seconds Duration of the last run
# TYPE ${METRIC_PREFIX}_last_duration_seconds gauge
${METRIC_PREFIX}_last_duration_seconds $duration
# HELP ${METRIC_PREFIX}_last_size_bytes Size of the copy made by the last successful run
# TYPE ${METRIC_PREFIX}_last_size_bytes gauge
${METRIC_PREFIX}_last_size_bytes $SIZE
# HELP ${METRIC_PREFIX}_source_mtime_seconds When Mosquitto last saved the copied file (unix time; stale = broker not saving)
# TYPE ${METRIC_PREFIX}_source_mtime_seconds gauge
${METRIC_PREFIX}_source_mtime_seconds $SOURCE_MTIME
# HELP ${METRIC_PREFIX}_last_timestamp Unix timestamp of the last run
# TYPE ${METRIC_PREFIX}_last_timestamp gauge
${METRIC_PREFIX}_last_timestamp $(date +%s)
EOF
    then
        warn "metrics not written: write to $tmp failed"
        rm -f "$tmp"
        return 0
    fi
    chgrp "$METRIC_GROUP" "$tmp" 2>/dev/null || true
    chmod 0644 "$tmp"
    mv -fT "$tmp" "$METRIC_FILE" || { warn "metrics not written: mv to $METRIC_FILE failed"; rm -f "$tmp"; }
    return 0
}

cleanup() {
    [[ -n "$TMP" ]] && rm -f -- "$TMP"
    return 0
}
trap cleanup EXIT

finish() {
    EXIT_CODE="$1"
    write_metrics
    exit "$EXIT_CODE"
}

# ---- CHECKS ----
if ! getent group "$EXPORT_GROUP" >/dev/null; then
    warn "group '$EXPORT_GROUP' does not exist"
    finish 2
fi
if [[ ! -f "$DB_FILE" ]]; then
    warn "persistence file not found: $DB_FILE"
    finish 3
fi

# ---- EXPORT DIR ----
# root:$EXPORT_GROUP 0750: the file can hold message payloads.
# Missing parents are created 0755 (umask 077 would make them 0700 and lock
# the backup user out).
if ! { (umask 022 && mkdir -p -- "$EXPORT_DIR") && chown root:"$EXPORT_GROUP" -- "$EXPORT_DIR" \
        && chmod 0750 -- "$EXPORT_DIR"; }; then
    warn "cannot prepare $EXPORT_DIR"
    finish 4
fi
if ! TMP="$(mktemp "${EXPORT_DIR%/}/.mosquitto.db.XXXXXX")"; then
    warn "cannot create a temp file in $EXPORT_DIR"
    TMP=""
    finish 4
fi

say "Copying $DB_FILE"

# ---- COPY ----
# cp reads one inode start to end: if Mosquitto renames a new save over the
# file meanwhile, the copy is still the complete previous save.
if ! cp --preserve=timestamps -- "$DB_FILE" "$TMP"; then
    warn "copy of $DB_FILE failed"
    finish 5
fi

# ---- VERIFY ----
magic=$(head -c 15 -- "$TMP" | od -An -v -tx1 | tr -d ' \n')
if [[ "$magic" != "$DB_MAGIC" ]]; then
    warn "$DB_FILE is not a Mosquitto persistence file (empty, or header '${magic:-none}')"
    finish 6
fi

# ---- INSTALL ----
if ! { chgrp "$EXPORT_GROUP" -- "$TMP" && chmod 0640 -- "$TMP" && mv -fT -- "$TMP" "$EXPORT_FILE"; }; then
    warn "could not move the copy to $EXPORT_FILE"
    finish 7
fi
TMP=""
SIZE=$(stat -c %s -- "$EXPORT_FILE")
SOURCE_MTIME=$(stat -c %Y -- "$EXPORT_FILE")
SUCCESS=1
say "Copy ready: $EXPORT_FILE ($SIZE bytes, saved $(date -d "@$SOURCE_MTIME" -Is))"
finish 0
