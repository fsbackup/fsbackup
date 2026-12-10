#!/usr/bin/env bash
set -u
set -o pipefail

# =============================================================================
# fs-runner.sh — ZFS-native snapshot executor
#
# Rsyncs each target to its flat ZFS dataset (SNAPSHOT_ROOT/CLASS/ID) and
# takes a ZFS snapshot after each successful run. Snapshot naming:
#   daily   → @daily-YYYY-MM-DD
#   weekly  → @weekly-YYYY-Www
#   monthly → @monthly-YYYY-MM
#
# Retention is managed by fs-retention.sh (custom-named snapshots), not this script.
#
# Logging (lib/log.sh): $LOG_DIR/backup-<class>.log gets everything (rsync
# stats, snapshot names, provisioning output). journald (stdout/stderr) gets the
# run start, one result line per target, the summary, and errors/warnings.
# =============================================================================

. /etc/fsbackup/fsbackup.conf
LOG_DIR="${LOG_DIR:-/var/log/fsbackup}"
. "$(dirname "$(readlink -f "$0")")/../lib/log.sh" || { echo "fs-runner: cannot load lib/log.sh" >&2; exit 2; }
. "$(dirname "$(readlink -f "$0")")/../lib/prom.sh" || { echo "fs-runner: cannot load lib/prom.sh" >&2; exit 2; }

CONFIG_FILE="/etc/fsbackup/targets.yml"
# LOG_FILE is set by log_init after --class is parsed (backup-<class>.log)
# Node exporter textfile collector dir: NODEEXP_DIR from fsbackup.conf
NODEEXP_DIR="${NODEEXP_DIR:-/var/lib/prometheus/node-exporter}"

BACKUP_SSH_USER="backup"

# ZFS dataset root derived from SNAPSHOT_ROOT (strip leading /)
ZFS_DATASET="${SNAPSHOT_ROOT#/}"

SNAPSHOT_TYPE="$1"
shift || true

CLASS=""
TARGET_FILTER=""
DRY_RUN=0

usage() {
  echo "Usage: fs-runner.sh <daily|weekly|monthly> --class <class> [--target <id>] [--dry-run]"
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --class) CLASS="$2"; shift 2 ;;
    --target) TARGET_FILTER="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) usage ;;
  esac
done

[[ -n "$CLASS" ]] || usage
# --class and --target become file names (backup-<class>.log, the prom file)
# and are spliced into yq/jq expressions, so only plain name components pass.
valid_name() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ && "$1" != .* ]]; }
valid_name "$CLASS" || { echo "fs-runner: invalid --class: $CLASS" >&2; exit 2; }
[[ -z "$TARGET_FILTER" ]] || valid_name "$TARGET_FILTER" || { echo "fs-runner: invalid --target: $TARGET_FILTER" >&2; exit 2; }
log_init "backup-${CLASS}"

PROM_FILE="${NODEEXP_DIR}/fsbackup_runner_${CLASS}.prom"
NOW_EPOCH="$(date +%s)"
RUN_SCOPE_FULL=1
[[ -n "$TARGET_FILTER" ]] && RUN_SCOPE_FULL=0

# Max rsync stderr lines per target sent to journald; the rest go to the file.
RSYNC_ERR_JOURNAL_MAX=10

# Recorded as a target's exit code when rsync succeeded but `zfs snapshot`
# failed. Outside 0-255, so it can't be mistaken for an rsync exit code.
RC_ZFS_SNAPSHOT_FAILED=1000

is_local_host() {
  local h="$1"
  [[ "$h" == "localhost" ]] && return 0
  [[ "$h" == "$(hostname -s)" ]] && return 0
  [[ "$h" == "$(hostname -f 2>/dev/null)" ]] && return 0
  return 1
}

_rsync_stat() {
  local label="$1" stats_file="$2"
  local raw
  raw=$(grep -m1 "^${label}" "$stats_file" 2>/dev/null) || { echo 0; return; }
  echo "$raw" | grep -oP '[\d,]+' | head -1 | tr -d ',' || echo 0
}

# -----------------------------------------------------------------------------
# Load targets
# -----------------------------------------------------------------------------

if [[ -n "$TARGET_FILTER" ]]; then
  mapfile -t TARGETS < <(
    yq eval -o=json ".${CLASS}[]" "$CONFIG_FILE" | jq -c "select(.id == \"${TARGET_FILTER}\")"
  )
else
  mapfile -t TARGETS < <(
    yq eval -o=json ".${CLASS}[]" "$CONFIG_FILE" | jq -c .
  )
fi

[[ "${#TARGETS[@]}" -eq 0 ]] && {
  error "runner" "No targets found (class=${CLASS} target=${TARGET_FILTER:-<all>})"
  exit 2
}

# -----------------------------------------------------------------------------
# One run per class at a time (#139)
# -----------------------------------------------------------------------------
# Two runs of a class would rsync into the same datasets and race on
# fsbackup_runner_<class>.prom (timer, web UI "Start" or "Back up now", CLI).
# A full run waits, so a scheduled run is never skipped; a --target run is
# started by hand, so it gives up at once (exit 75) and can be retried.
# The lock lives in fsbackup's home (0710, writable only by fsbackup) and is
# created 0600, so no other user can open it to hold it. Dry runs change
# nothing and don't take it. If it can't be opened, the run goes ahead.
# Root doesn't take it either: it would create the file root-owned, which
# locks fsbackup's runs out of it, and it would open a name in a directory
# fsbackup controls. The runner is meant to run as fsbackup.
RUNNER_LOCK="/var/lib/fsbackup/runner-${CLASS}.lock"
if [[ "$DRY_RUN" -eq 0 && "$EUID" -eq 0 ]]; then
  error "runner" "running as root: not taking the ${CLASS} run lock (run it as fsbackup: sudo -u fsbackup)"
elif [[ "$DRY_RUN" -eq 0 ]]; then
  _umask="$(umask)"; umask 077
  if { exec {RUNNER_LOCK_FD}>>"$RUNNER_LOCK"; } 2>/dev/null; then
    umask "$_umask"
    if ! flock -n "$RUNNER_LOCK_FD"; then
      if [[ "$RUN_SCOPE_FULL" -eq 0 ]]; then
        error "runner" "another ${CLASS} run is in progress; try again when it has finished"
        exit 75
      fi
      event "runner" "waiting for the ${CLASS} run in progress to finish"
      flock "$RUNNER_LOCK_FD"
      NOW_EPOCH="$(date +%s)"
    fi
  else
    umask "$_umask"
    error "runner" "cannot open lock ${RUNNER_LOCK}; running without it"
  fi
fi

# Run a command without the lock fd, so nothing it leaves behind (e.g. an ssh
# ControlPersist master started by rsync) keeps holding the lock.
without_lock() {
  if [[ -n "${RUNNER_LOCK_FD:-}" ]]; then
    "$@" {RUNNER_LOCK_FD}>&-
  else
    "$@"
  fi
}

case "$SNAPSHOT_TYPE" in
  daily)   DATE_STR="$(date +%F)" ;;
  weekly)  DATE_STR="$(date +%G-W%V)" ;;
  monthly) DATE_STR="$(date +%Y-%m)" ;;
  *)       DATE_STR="$(date +%F)" ;;
esac

SNAP_SUFFIX="${SNAPSHOT_TYPE}-${DATE_STR}"

RUN_START=$SECONDS
DRY_TAG=""
[[ "$DRY_RUN" -eq 1 ]] && DRY_TAG=" (dry-run)"
event "runner" "fs-runner starting: type=${SNAPSHOT_TYPE} class=${CLASS} target=${TARGET_FILTER:-<all>} snap=@${SNAP_SUFFIX}${DRY_TAG}"

# -----------------------------------------------------------------------------
# Auto-provision missing datasets
# -----------------------------------------------------------------------------
# The runner runs as fsbackup, which cannot create datasets itself — Linux ZFS
# does not honor delegated mounts via `zfs allow` — so provisioning goes through
# a sudoers drop-in scoped to fs-provision.sh (written by fs-install.sh step 5).

PROVISION_NEEDED=0
for t in "${TARGETS[@]}"; do
  id="$(jq -r '.id' <<<"$t")"
  [[ -d "${SNAPSHOT_ROOT}/${CLASS}/${id}" ]] || { PROVISION_NEEDED=1; break; }
done

if [[ "$PROVISION_NEEDED" -eq 1 ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "provision" "dry-run: missing dataset(s) detected — would run fs-provision.sh"
  elif sudo -n /opt/fsbackup/bin/fs-provision.sh 2>&1 | log_stream "provision"; then
    log "provision" "missing dataset(s) detected — fs-provision.sh completed"
  else
    error "provision" "fs-provision.sh failed — missing datasets will be skipped (check sudoers drop-in)"
  fi
fi

# -----------------------------------------------------------------------------
# Load the previous run's metrics (#121)
# -----------------------------------------------------------------------------
# The prom file sits in the node_exporter textfile dir, which fsbackup and the
# nodeexp_txt group (patchcheck, node_exporter) can write, with no sticky bit,
# so its contents are untrusted. Before #121 a planted value such as a[$(cmd)]
# ran cmd when bash evaluated it in $(( )), planted lines were carried into the
# new file verbatim, and a FIFO in its place blocked the run. Now only a
# regular, non-symlink file is read (size- and time-limited), and only lines of
# the exact form
#   <known per-target metric>{class="<CLASS>",target="<id of this class>"} <number>
#   <class result metric>{class="<CLASS>"} <integer>
# are kept, re-rendered from the parsed parts. Everything else is dropped.

# Every target id of the class, not just --target: a partial run carries the
# other targets' metrics forward.
declare -A CLASS_IDS
while IFS= read -r _id; do
  _id="${_id%$'\r'}"
  valid_name "$_id" && CLASS_IDS["$_id"]=1
done < <(yq eval ".${CLASS}[].id" "$CONFIG_FILE" 2>/dev/null)

PER_TARGET_METRICS=" fsbackup_snapshot_last_success fsbackup_snapshot_last_failure fsbackup_snapshot_bytes fsbackup_snapshot_files_total fsbackup_snapshot_files_created fsbackup_snapshot_files_deleted fsbackup_snapshot_transferred_bytes fsbackup_runner_target_last_seen fsbackup_runner_target_last_exit_code fsbackup_runner_target_failures_total "

# The class result, written only by a full run of the class (#142).
CLASS_RESULT_METRICS=(fsbackup_runner_success fsbackup_runner_failed fsbackup_runner_last_exit_code)

declare -A FAILURE_COUNTERS     # target -> non-negative integer
declare -A PREV_LAST_SUCCESS    # target -> unix timestamp
declare -A PREV_CLASS_RESULT    # class result metric -> non-negative integer
PREV_LINES=()                   # validated per-target lines, re-rendered

if [[ -f "$PROM_FILE" && ! -L "$PROM_FILE" ]]; then
  prom_re='^(fsbackup_[a-z_]+)\{class="([A-Za-z0-9._-]+)",target="([A-Za-z0-9._-]+)"\} ([0-9]+(\.[0-9]+)?)$'
  class_re='^(fsbackup_[a-z_]+)\{class="([A-Za-z0-9._-]+)"\} ([0-9]+)$'
  while IFS= read -r line; do
    if [[ "$line" =~ $class_re ]]; then
      metric="${BASH_REMATCH[1]}"
      if [[ "${BASH_REMATCH[2]}" == "$CLASS" && " ${CLASS_RESULT_METRICS[*]} " == *" ${metric} "* ]]; then
        PREV_CLASS_RESULT["$metric"]="${BASH_REMATCH[3]}"
      fi
      continue
    fi
    [[ "$line" =~ $prom_re ]] || continue
    metric="${BASH_REMATCH[1]}"; pcls="${BASH_REMATCH[2]}"
    target="${BASH_REMATCH[3]}"; value="${BASH_REMATCH[4]}"
    [[ "$pcls" == "$CLASS" && -n "${CLASS_IDS[$target]:-}" ]] || continue
    [[ "$PER_TARGET_METRICS" == *" ${metric} "* ]] || continue
    case "$metric" in
      fsbackup_runner_target_failures_total)
        [[ "$value" =~ ^[0-9]+$ ]] || continue
        FAILURE_COUNTERS["$target"]="$value" ;;
      fsbackup_snapshot_last_success)
        PREV_LAST_SUCCESS["$target"]="$value" ;;
    esac
    PREV_LINES+=("${metric}{class=\"${CLASS}\",target=\"${target}\"} ${value}")
  done < <(timeout 10 head -c 1048576 -- "$PROM_FILE" 2>/dev/null)
fi

# -----------------------------------------------------------------------------
# Execution
# -----------------------------------------------------------------------------

TOTAL=0
SUCCEEDED=0
FAILED=0

PROM_TMP="$(mktemp)"

# For partial runs, carry forward existing per-target metrics for targets not
# being re-run so they are not wiped from the prom file.
# Uses the validated PREV_LINES only; failure counters are re-emitted from
# FAILURE_COUNTERS and the class result from PREV_CLASS_RESULT below.
if [[ "$RUN_SCOPE_FULL" -eq 0 ]]; then
  for line in "${PREV_LINES[@]}"; do
    [[ "$line" == fsbackup_runner_target_failures_total\{* ]] && continue
    [[ "$line" == *"target=\"${TARGET_FILTER}\"}"* ]] && continue
    echo "$line"
  done >> "$PROM_TMP"
fi

for t in "${TARGETS[@]}"; do
  ((TOTAL++))

  id="$(jq -r '.id' <<<"$t")"
  host="$(jq -r '.host' <<<"$t")"
  src="$(jq -r '.source' <<<"$t")"
  rsync_opts="$(jq -r '.rsync_opts // empty' <<<"$t")"

  DEST="${SNAPSHOT_ROOT}/${CLASS}/${id}"

  if [[ ! -d "$DEST" ]]; then
    error "$id" "dataset not found at $DEST — skipping (run fs-provision.sh?)"
    ((FAILED++))
    FAILURE_COUNTERS["$id"]=$(( 10#${FAILURE_COUNTERS["$id"]:-0} + 1 ))
    continue
  fi

  log "$id" "Starting snapshot"
  T_START=$SECONDS

  RSYNC_CMD=(rsync -a --delete --stats)
  [[ "$DRY_RUN" -eq 1 ]] && RSYNC_CMD+=(-n)
  [[ -n "$rsync_opts" ]] && RSYNC_CMD+=($rsync_opts)

  # rsync output (--stats) goes to the log file only; stderr is reported below.
  RSYNC_STATS_TMP="$(mktemp)"
  RSYNC_ERR_TMP="$(mktemp)"
  if is_local_host "$host"; then
    without_lock "${RSYNC_CMD[@]}" "${src%/}/" "$DEST/" 2>"$RSYNC_ERR_TMP" >"$RSYNC_STATS_TMP"
  else
    without_lock "${RSYNC_CMD[@]}" "${BACKUP_SSH_USER}@${host}:${src%/}/" "$DEST/" 2>"$RSYNC_ERR_TMP" >"$RSYNC_STATS_TMP"
  fi
  rc=$?
  T_DUR=$(( SECONDS - T_START ))

  log_stream "$id" <"$RSYNC_STATS_TMP"

  # rsync errors/warnings: the first few also go to journald, all to the file.
  if [[ -s "$RSYNC_ERR_TMP" ]]; then
    n_err=0
    while IFS= read -r errline; do
      n_err=$((n_err + 1))
      if [[ "$n_err" -le "$RSYNC_ERR_JOURNAL_MAX" ]]; then
        error "$id" "rsync: $errline"
      else
        log "$id" "rsync: $errline"
      fi
    done < "$RSYNC_ERR_TMP"
    if [[ "$n_err" -gt "$RSYNC_ERR_JOURNAL_MAX" ]]; then
      error "$id" "rsync: $(( n_err - RSYNC_ERR_JOURNAL_MAX )) more rsync error line(s) in ${LOG_FILE}"
    fi
  fi
  rm -f "$RSYNC_ERR_TMP"

  # Take the ZFS snapshot after a successful rsync. The rsync alone only updates
  # the live dataset, which the next run overwrites, so the target succeeds only
  # if the snapshot exists afterwards.
  LAST_SUCCESS="$NOW_EPOCH"
  if [[ $rc -eq 0 ]]; then
    SNAP_NAME="${ZFS_DATASET}/${CLASS}/${id}@${SNAP_SUFFIX}"
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "$id" "dry-run: would create ZFS snapshot @${SNAP_SUFFIX}"
    elif zfs_err="$(zfs snapshot "$SNAP_NAME" 2>&1)"; then
      log "$id" "ZFS snapshot: @${SNAP_SUFFIX}"
    elif snap_created="$(zfs get -Hp -o value creation "$SNAP_NAME" 2>/dev/null)" \
         && [[ "$snap_created" =~ ^[0-9]+$ ]]; then
      # An earlier run of this type already took it (e.g. a second daily run
      # today). That snapshot is the restore point; last_success is its time.
      LAST_SUCCESS="$snap_created"
      event "$id" "ZFS snapshot @${SNAP_SUFFIX} already exists (taken $(date -d "@${snap_created}" '+%F %T')): live copy refreshed, no new snapshot"
    else
      error "$id" "ZFS snapshot @${SNAP_SUFFIX} failed${zfs_err:+: ${zfs_err//$'\n'/ }}"
      rc=$RC_ZFS_SNAPSHOT_FAILED
    fi
  fi

  if [[ $rc -eq 0 ]]; then
    ((SUCCEEDED++))
    SNAP_BYTES="$(du -sb "$DEST" 2>/dev/null | awk '{print $1}' || echo 0)"

    STAT_FILES_TOTAL="$(_rsync_stat "Number of files:" "$RSYNC_STATS_TMP")"
    STAT_FILES_CREATED="$(_rsync_stat "Number of created files:" "$RSYNC_STATS_TMP")"
    STAT_FILES_DELETED="$(_rsync_stat "Number of deleted files:" "$RSYNC_STATS_TMP")"
    STAT_TRANSFERRED="$(_rsync_stat "Total transferred file size:" "$RSYNC_STATS_TMP")"

    cat >>"$PROM_TMP" <<EOF
fsbackup_snapshot_last_success{class="${CLASS}",target="${id}"} ${LAST_SUCCESS}
fsbackup_snapshot_bytes{class="${CLASS}",target="${id}"} ${SNAP_BYTES}
fsbackup_snapshot_files_total{class="${CLASS}",target="${id}"} ${STAT_FILES_TOTAL}
fsbackup_snapshot_files_created{class="${CLASS}",target="${id}"} ${STAT_FILES_CREATED}
fsbackup_snapshot_files_deleted{class="${CLASS}",target="${id}"} ${STAT_FILES_DELETED}
fsbackup_snapshot_transferred_bytes{class="${CLASS}",target="${id}"} ${STAT_TRANSFERRED}
fsbackup_runner_target_last_seen{class="${CLASS}",target="${id}"} ${NOW_EPOCH}
fsbackup_runner_target_last_exit_code{class="${CLASS}",target="${id}"} 0
EOF

    FAILURE_COUNTERS["$id"]="${FAILURE_COUNTERS["$id"]:-0}"
    event "$id" "Snapshot complete (exit 0) duration=${T_DUR}s transferred=${STAT_TRANSFERRED} size=${SNAP_BYTES}${DRY_TAG}"

  else
    ((FAILED++))
    FAILURE_COUNTERS["$id"]=$(( 10#${FAILURE_COUNTERS["$id"]:-0} + 1 ))

    cat >>"$PROM_TMP" <<EOF
fsbackup_snapshot_last_failure{class="${CLASS}",target="${id}"} ${NOW_EPOCH}
fsbackup_runner_target_last_seen{class="${CLASS}",target="${id}"} ${NOW_EPOCH}
fsbackup_runner_target_last_exit_code{class="${CLASS}",target="${id}"} ${rc}
EOF
    if [[ -n "${PREV_LAST_SUCCESS[$id]:-}" ]]; then
      echo "fsbackup_snapshot_last_success{class=\"${CLASS}\",target=\"${id}\"} ${PREV_LAST_SUCCESS[$id]}" >>"$PROM_TMP"
    fi
    if [[ $rc -eq $RC_ZFS_SNAPSHOT_FAILED ]]; then
      error "$id" "Snapshot FAILED (rsync ok, zfs snapshot failed: code ${rc}) duration=${T_DUR}s"
    else
      error "$id" "Snapshot FAILED (exit ${rc}) duration=${T_DUR}s${DRY_TAG}"
    fi
  fi

  rm -f "$RSYNC_STATS_TMP"

done

# -----------------------------------------------------------------------------
# Emit monotonic failure counters
# -----------------------------------------------------------------------------

for target in "${!FAILURE_COUNTERS[@]}"; do
  echo "fsbackup_runner_target_failures_total{class=\"${CLASS}\",target=\"${target}\"} ${FAILURE_COUNTERS[$target]}" >>"$PROM_TMP"
done

# -----------------------------------------------------------------------------
# Class-level metrics
# -----------------------------------------------------------------------------

if [[ "$RUN_SCOPE_FULL" -eq 1 ]]; then
  cat >>"$PROM_TMP" <<EOF
fsbackup_runner_success{class="${CLASS}"} ${SUCCEEDED}
fsbackup_runner_failed{class="${CLASS}"} ${FAILED}
fsbackup_runner_last_exit_code{class="${CLASS}"} $([[ "$FAILED" -gt 0 ]] && echo 1 || echo 0)
EOF
else
  # A --target run doesn't decide the class result: keep the last full run's,
  # or the class status (dashboard, web UI, alerts) vanishes until the next one.
  for metric in "${CLASS_RESULT_METRICS[@]}"; do
    if [[ -n "${PREV_CLASS_RESULT[$metric]:-}" ]]; then
      echo "${metric}{class=\"${CLASS}\"} ${PREV_CLASS_RESULT[$metric]}" >>"$PROM_TMP"
    fi
  done
fi

echo "fsbackup_runner_run_scope{class=\"${CLASS}\"} ${RUN_SCOPE_FULL}" >>"$PROM_TMP"

# -----------------------------------------------------------------------------
# Write atomically
# -----------------------------------------------------------------------------

# A dry run took no snapshot, so it must not publish metrics: it would report
# every target as backed up now (last_success, exit 0) and could mask a real
# failure until the next real run (#123; same as retention's dry run, #102).
if [[ "$DRY_RUN" -eq 1 ]]; then
  rm -f "$PROM_TMP"
  log "runner" "dry-run: metrics not written (${PROM_FILE} unchanged)"
else
  # PROM_TMP is a private scratch file built up during the run; prom_write
  # installs a copy next to PROM_FILE and renames it into place.
  prom_write "$PROM_FILE" <"$PROM_TMP" || error "runner" "failed to write ${PROM_FILE}"
  rm -f "$PROM_TMP"
fi

# The class result is fsbackup_runner_last_exit_code{class} above. (Up to v2.2
# it was also written to $LOG_DIR/<class>_exit_code for the v1 promote step;
# nothing reads that file now, and a root shell writing into LOG_DIR would
# follow any symlink fsbackup planted there, so it is no longer written.)

event "runner" "fs-runner complete: type=${SNAPSHOT_TYPE} class=${CLASS} total=${TOTAL} ok=${SUCCEEDED} failed=${FAILED} duration=$(( SECONDS - RUN_START ))s${DRY_TAG}"

exit 0
