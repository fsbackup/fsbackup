#!/usr/bin/env bash
# fs-prometheus-prebackup.sh — runs ON the Prometheus host (as root, from
# prometheus-prebackup.timer) shortly before fsbackup's nightly pull.
#
#   1. POST /api/v1/admin/tsdb/snapshot (needs --web.enable-admin-api)
#   2. point $SNAPSHOT_BASE/current_snapshot at the new snapshot (relative
#      link, so it survives the volume moving); the fsbackup target's source
#      is that link
#   3. prune: keep the newest $KEEP_SNAPSHOTS snapshots, delete the rest
#      (Prometheus never deletes snapshots itself; they hard-link TSDB blocks,
#      so old ones pin blocks that compaction/retention already removed)
#   4. write prometheus_snapshot_*.prom for the node-exporter textfile collector
#
# Every setting below can be overridden from the environment (e.g. a systemd
# drop-in with Environment=KEEP_SNAPSHOTS=5). PRUNE_DRY_RUN=1 lists what the
# prune would delete without deleting it.
#
# Exit codes: 0 ok, 1 already running, 2 API call failed, 3 no snapshot name
# in response, 4 snapshot dir not found, 5 snapshot has no blocks,
# 6 snapshot ok but pruning failed, 7 could not create the link.

set -u
set -o pipefail

# ---- CONFIG ----
# Full snapshot endpoint. Behind a proxy or with --web.route-prefix, set it in a
# drop-in, e.g. https://prometheus.example.com/prometheus/api/v1/admin/tsdb/snapshot
: "${API_URL:=http://localhost:9090/api/v1/admin/tsdb/snapshot}"
: "${SNAPSHOT_BASE:=/docker/volumes/prometheus/prometheus_data/snapshots}"
: "${KEEP_SNAPSHOTS:=3}"
: "${PRUNE_DRY_RUN:=0}"
: "${NODEEXP_DIR:=/var/lib/prometheus/node-exporter}"
: "${LOCKFILE:=/run/fs-prometheus-prebackup.lock}"

TAG="prometheus-prebackup"
METRIC_PREFIX="prometheus_snapshot"
METRIC_FILE="${NODEEXP_DIR%/}/${METRIC_PREFIX}.prom"
METRIC_GROUP="nodeexp_txt"
LINK_PATH="$SNAPSHOT_BASE/current_snapshot"
# Snapshot dir names, e.g. 20261209T075515Z-0a89cdfdb50bc29b. They sort
# chronologically; only names matching this are ever pruned.
SNAP_NAME_RE='^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{16}$'

say()  { echo "[$TAG] $*"; }
warn() { echo "[$TAG] ERROR $*" >&2; }

if ! [[ "$KEEP_SNAPSHOTS" =~ ^[0-9]+$ ]] || (( 10#$KEEP_SNAPSHOTS < 1 )); then
    warn "KEEP_SNAPSHOTS must be a whole number >= 1 (got '$KEEP_SNAPSHOTS')"
    exit 2
fi
KEEP_SNAPSHOTS=$((10#$KEEP_SNAPSHOTS))

# ---- LOCK ----
# /run, not world-writable /run/lock: another user could create and hold the
# lock file there and make every run skip itself. umask 077 keeps the lock
# unreadable too (flock works on a read-only fd); the metrics file gets an
# explicit chmod 0644 below.
umask 077
exec 9>"$LOCKFILE" || { warn "cannot open lock $LOCKFILE"; exit 1; }
flock -n 9 || { warn "snapshot already running"; exit 1; }

START_TS=$(date +%s.%N)
EXIT_CODE=1
SUCCESS=0
BLOCK_COUNT=0
PRUNED=0
PRUNE_ERRORS=0
RETAINED=0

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
# HELP ${METRIC_PREFIX}_last_success Whether the last run created and linked a snapshot (1=yes,0=no)
# TYPE ${METRIC_PREFIX}_last_success gauge
${METRIC_PREFIX}_last_success $SUCCESS
# HELP ${METRIC_PREFIX}_last_exit_code Exit code of the last run (6 = snapshot ok, pruning failed)
# TYPE ${METRIC_PREFIX}_last_exit_code gauge
${METRIC_PREFIX}_last_exit_code $EXIT_CODE
# HELP ${METRIC_PREFIX}_last_duration_seconds Duration of the last run
# TYPE ${METRIC_PREFIX}_last_duration_seconds gauge
${METRIC_PREFIX}_last_duration_seconds $duration
# HELP ${METRIC_PREFIX}_last_block_count Number of TSDB blocks in the last snapshot
# TYPE ${METRIC_PREFIX}_last_block_count gauge
${METRIC_PREFIX}_last_block_count $BLOCK_COUNT
# HELP ${METRIC_PREFIX}_last_pruned_count Snapshots deleted by the last run
# TYPE ${METRIC_PREFIX}_last_pruned_count gauge
${METRIC_PREFIX}_last_pruned_count $PRUNED
# HELP ${METRIC_PREFIX}_last_prune_errors Snapshots the last run failed to delete
# TYPE ${METRIC_PREFIX}_last_prune_errors gauge
${METRIC_PREFIX}_last_prune_errors $PRUNE_ERRORS
# HELP ${METRIC_PREFIX}_retained_count Snapshots on disk after the last run
# TYPE ${METRIC_PREFIX}_retained_count gauge
${METRIC_PREFIX}_retained_count $RETAINED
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

finish() {
    EXIT_CODE="$1"
    write_metrics
    exit "$EXIT_CODE"
}

# list_snapshots: snapshot dir names (real dirs only, not links), oldest first.
list_snapshots() {
    find "$SNAPSHOT_BASE" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' \
        | grep -E "$SNAP_NAME_RE" | LC_ALL=C sort
}

# delete_snapshot <name>: Prometheus has no delete API; remove the directory.
delete_snapshot() {
    rm -rf --one-file-system -- "${SNAPSHOT_BASE:?}/$1"
}

# prune <keep-name>: delete all but the newest $KEEP_SNAPSHOTS, never <keep-name>.
prune() {
    local keep_name="$1" snaps n_del name
    mapfile -t snaps < <(list_snapshots)
    n_del=$(( ${#snaps[@]} - KEEP_SNAPSHOTS ))
    if (( n_del <= 0 )); then
        RETAINED=${#snaps[@]}
        say "Prune: ${#snaps[@]} snapshot(s), keeping up to $KEEP_SNAPSHOTS; nothing to delete"
        return 0
    fi
    say "Prune: ${#snaps[@]} snapshot(s), keeping newest $KEEP_SNAPSHOTS; deleting $n_del"
    for name in "${snaps[@]:0:n_del}"; do
        [[ "$name" == "$keep_name" ]] && continue
        if [[ "$PRUNE_DRY_RUN" == "1" ]]; then
            say "Prune (dry run): would delete $name"
        elif delete_snapshot "$name"; then
            PRUNED=$((PRUNED + 1))
        else
            warn "Prune: failed to delete $name"
            PRUNE_ERRORS=$((PRUNE_ERRORS + 1))
        fi
    done
    RETAINED=$(list_snapshots | wc -l)
    say "Prune: deleted $PRUNED, failed $PRUNE_ERRORS, $RETAINED remain"
}

say "Starting snapshot..."

# Remove the link first: if the snapshot fails, the backup fails loudly
# instead of silently copying a stale snapshot.
rm -f "$LINK_PATH"

# ---- CREATE SNAPSHOT ----
if ! RESPONSE=$(curl -sS --fail --max-time 300 -XPOST "$API_URL"); then
    warn "snapshot API call failed ($API_URL)"
    finish 2
fi

SNAP_ID=$(jq -r '.data.name // empty' <<<"$RESPONSE" 2>/dev/null)
if ! [[ "$SNAP_ID" =~ $SNAP_NAME_RE ]]; then
    warn "could not extract a snapshot name from the API response"
    finish 3
fi

SNAP_PATH="$SNAPSHOT_BASE/$SNAP_ID"

# Wait up to 5 seconds for filesystem visibility
for _ in {1..5}; do
    [[ -d "$SNAP_PATH" ]] && break
    sleep 1
done
if [[ ! -d "$SNAP_PATH" ]]; then
    warn "snapshot directory not found: $SNAP_PATH"
    finish 4
fi

# Count block directories (ULIDs: 26 Crockford base32 chars)
BLOCK_COUNT=$(find "$SNAP_PATH" -mindepth 1 -maxdepth 1 -type d \
    -regextype posix-extended -regex '.*/[0-9A-HJKMNP-TV-Z]{26}' | wc -l)
if (( BLOCK_COUNT == 0 )); then
    warn "snapshot $SNAP_ID contains zero blocks"
    finish 5
fi

# ---- LINK (relative: the target is a sibling of the link) ----
if ! ln -sfnT "$SNAP_ID" "$LINK_PATH"; then
    warn "could not create $LINK_PATH"
    finish 7
fi
SUCCESS=1
say "Snapshot ready: $SNAP_ID ($BLOCK_COUNT blocks)"

# ---- PRUNE (only after a good snapshot is linked) ----
prune "$SNAP_ID"

if (( PRUNE_ERRORS > 0 )); then
    finish 6
fi
finish 0
