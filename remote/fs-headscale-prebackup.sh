#!/usr/bin/env bash
# fs-headscale-prebackup.sh — runs ON the Headscale host (as root, from
# headscale-prebackup.timer) shortly before fsbackup's nightly pull.
#
# Headscale keeps its state in SQLite in WAL mode. Copying db.sqlite and
# db.sqlite-wal file by file while Headscale runs can catch the two at
# different moments, so this script takes a consistent copy with SQLite's
# online backup API instead:
#
#   1. sqlite3 .backup of $DB_FILE (opened read-only) into a temp file in
#      $EXPORT_DIR
#   2. switch the copy to rollback-journal mode, so it is one self-contained
#      file, and run PRAGMA integrity_check on it
#   3. check that it has Headscale's nodes table (catches a wrong DB_FILE)
#   4. rename it to $EXPORT_DIR/db.sqlite (mode 0640, group $EXPORT_GROUP);
#      the fsbackup target's source is $EXPORT_DIR
#   5. write headscale_prebackup.prom for the node-exporter textfile collector
#
# Needs the sqlite3 CLI on the host (apt install sqlite3): the Headscale image
# has no shell to run it in. On failure the previous copy is left in place;
# alert on headscale_prebackup_last_success == 0.
#
# The database is not everything: noise_private.key and the config live next
# to it and are backed up from the Headscale volume itself.
#
# Restore: stop Headscale, delete db.sqlite-wal and db.sqlite-shm next to the
# live database (a leftover WAL would be replayed onto the restored file),
# copy db.sqlite over the live one, start Headscale.
#
# Every setting below can be overridden from the environment (e.g. a systemd
# drop-in with Environment=DB_FILE=/var/lib/headscale/db.sqlite).
#
# Exit codes: 0 ok, 1 already running, 2 bad config or sqlite3 missing,
# 3 database not found, 4 export dir problem, 5 backup failed, 6 copy failed
# the integrity check, 7 copy has no nodes table, 8 could not move the copy
# into place.

set -u
set -o pipefail

# ---- CONFIG ----
: "${DB_FILE:=/docker/volumes/headscale/db/db.sqlite}"
: "${EXPORT_DIR:=/exports/headscale}"
: "${EXPORT_GROUP:=backup}"
: "${BUSY_TIMEOUT_MS:=30000}"
: "${NODEEXP_DIR:=/var/lib/prometheus/node-exporter}"
: "${LOCKFILE:=/run/fs-headscale-prebackup.lock}"

TAG="headscale-prebackup"
METRIC_PREFIX="headscale_prebackup"
METRIC_FILE="${NODEEXP_DIR%/}/${METRIC_PREFIX}.prom"
METRIC_GROUP="nodeexp_txt"
EXPORT_FILE="${EXPORT_DIR%/}/db.sqlite"

say()  { echo "[$TAG] $*"; }
warn() { echo "[$TAG] ERROR $*" >&2; }

# ---- LOCK ----
# /run, not world-writable /run/lock: another user could create and hold the
# lock file there and make every run skip itself. umask 077 also keeps the
# temp copy private until it is chmod'ed below.
umask 077
exec 9>"$LOCKFILE" || { warn "cannot open lock $LOCKFILE"; exit 1; }
flock -n 9 || { warn "backup already running"; exit 1; }

START_TS=$(date +%s.%N)
EXIT_CODE=1
SUCCESS=0
SIZE=0
NODES=0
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
# HELP ${METRIC_PREFIX}_last_success Whether the last run produced a verified copy of the database (1=yes,0=no)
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
# HELP ${METRIC_PREFIX}_last_nodes Rows in the nodes table of the last copy
# TYPE ${METRIC_PREFIX}_last_nodes gauge
${METRIC_PREFIX}_last_nodes $NODES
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
    [[ -n "$TMP" ]] && rm -f -- "$TMP" "$TMP-journal" "$TMP-wal" "$TMP-shm"
    return 0
}
trap cleanup EXIT

finish() {
    EXIT_CODE="$1"
    write_metrics
    exit "$EXIT_CODE"
}

# ---- CHECKS ----
if ! [[ "$BUSY_TIMEOUT_MS" =~ ^[0-9]+$ ]]; then
    warn "BUSY_TIMEOUT_MS must be a whole number of milliseconds (got '$BUSY_TIMEOUT_MS')"
    finish 2
fi
# The temp path goes inside '...' in a sqlite3 dot-command.
if [[ "$EXPORT_DIR" == *"'"* ]]; then
    warn "EXPORT_DIR must not contain a single quote"
    finish 2
fi
if ! command -v sqlite3 >/dev/null 2>&1; then
    warn "sqlite3 not found (apt install sqlite3)"
    finish 2
fi
if ! getent group "$EXPORT_GROUP" >/dev/null; then
    warn "group '$EXPORT_GROUP' does not exist"
    finish 2
fi
if [[ ! -f "$DB_FILE" ]]; then
    warn "database not found: $DB_FILE"
    finish 3
fi

# ---- EXPORT DIR ----
# root:$EXPORT_GROUP 0750: the copy holds node and pre-auth keys.
# Missing parents are created 0755 (umask 077 would make them 0700 and lock
# the backup user out).
if ! { (umask 022 && mkdir -p -- "$EXPORT_DIR") && chown root:"$EXPORT_GROUP" -- "$EXPORT_DIR" \
        && chmod 0750 -- "$EXPORT_DIR"; }; then
    warn "cannot prepare $EXPORT_DIR"
    finish 4
fi
if ! TMP="$(mktemp "${EXPORT_DIR%/}/.db.sqlite.XXXXXX")"; then
    warn "cannot create a temp file in $EXPORT_DIR"
    TMP=""
    finish 4
fi

say "Backing up $DB_FILE"

# ---- BACKUP ----
# -readonly: this connection never writes the live database (and never
# checkpoints its WAL). The destination is opened separately, read-write.
if ! out=$(sqlite3 -readonly -bail -cmd ".timeout $BUSY_TIMEOUT_MS" \
        "$DB_FILE" ".backup '$TMP'" 2>&1); then
    warn "sqlite3 .backup failed: $out"
    finish 5
fi

# One self-contained file: readable without a -wal next to it.
if ! out=$(sqlite3 -bail "$TMP" "PRAGMA journal_mode=DELETE;" 2>&1) || [[ "$out" != "delete" ]]; then
    warn "could not switch the copy to rollback-journal mode: $out"
    finish 5
fi

# ---- VERIFY ----
if ! out=$(sqlite3 -readonly -bail "$TMP" "PRAGMA integrity_check;" 2>&1) || [[ "$out" != "ok" ]]; then
    warn "integrity_check failed on the copy: $(head -c 500 <<<"$out")"
    finish 6
fi
if ! out=$(sqlite3 -readonly -bail "$TMP" "SELECT count(*) FROM nodes;" 2>&1) || ! [[ "$out" =~ ^[0-9]+$ ]]; then
    warn "copy has no readable nodes table; is DB_FILE a Headscale database? ($out)"
    finish 7
fi
NODES=$out

# ---- INSTALL ----
if ! { chgrp "$EXPORT_GROUP" -- "$TMP" && chmod 0640 -- "$TMP" && mv -fT -- "$TMP" "$EXPORT_FILE"; }; then
    warn "could not move the copy to $EXPORT_FILE"
    finish 8
fi
TMP=""
SIZE=$(stat -c %s -- "$EXPORT_FILE")
SUCCESS=1
say "Backup ready: $EXPORT_FILE ($SIZE bytes, $NODES nodes)"
finish 0
