#!/usr/bin/env bash
set -u
set -o pipefail

# =============================================================================
# fs-zpool-metric.sh — how full is the backup pool?
#
# Run every 15 minutes by fsbackup-zpool-metric.timer, as fsbackup (zpool list
# and zfs list are read-only and need no root). Writes fsbackup_zpool.prom for
# the dashboard's capacity panels:
#
#   fsbackup_zpool_size_bytes{pool}        zpool list SIZE
#   fsbackup_zpool_allocated_bytes{pool}   zpool list ALLOC
#   fsbackup_zpool_free_bytes{pool}        zpool list FREE
#   fsbackup_snapshot_root_used_bytes{dataset}
#                                          zfs USED of the SNAPSHOT_ROOT dataset:
#                                          every target, snapshots included
#   fsbackup_snapshot_root_available_bytes{dataset}
#                                          zfs AVAIL there: room left for backups
#                                          (net of raidz parity, quotas and the
#                                          pool's reserved slop space)
#   fsbackup_zpool_checked_seconds{pool}   when this check last ran
#
# used / (used + available) is the "% used" the web UI's Volumes tab shows.
# allocated / size is zpool list's CAP. ZFS slows down as a pool fills, so
# alert well before 100% (80% is the usual line).
#
# Pool: ZFS_POOL from fsbackup.conf if set, else the pool holding SNAPSHOT_ROOT
# (the same rule as fs-scrub-check.sh).
#
# Usage: fs-zpool-metric.sh   (no arguments)
# Exit:  0 metric written, 1 a zpool/zfs query or the write failed (the old
#        file is left alone; fsbackup_zpool_checked_seconds shows it is
#        stale), 2 usage/config error.
#
# Functions below only touch their arguments; the script stops before the main
# body when sourced, so tests can call them with stub zpool/zfs commands.
# =============================================================================

POOL_RE='^[A-Za-z][A-Za-z0-9_.:-]*$'
DATASET_RE='^[A-Za-z][A-Za-z0-9_.:-]*(/[A-Za-z0-9_.:-]+)*$'

# resolve_dataset <snapshot_root> — the dataset mounted at the path; falls back
# to the repo convention (dataset = path without the leading /).
resolve_dataset() {
  local root="$1" ds
  ds="$(timeout 30 zfs list -H -o name -- "$root" 2>/dev/null)" || ds=""
  [[ -n "$ds" ]] || ds="${root#/}"
  printf '%s\n' "$ds"
}

# query_pool <pool> — "size alloc free" in bytes, or nothing on failure.
query_pool() {
  local out size alloc free
  out="$(timeout 30 zpool list -Hp -o size,alloc,free -- "$1" 2>/dev/null)" || return 1
  read -r size alloc free <<<"$out"
  [[ "$size" =~ ^[0-9]+$ && "$alloc" =~ ^[0-9]+$ && "$free" =~ ^[0-9]+$ ]] || return 1
  printf '%s %s %s\n' "$size" "$alloc" "$free"
}

# query_dataset <dataset> — "used available" in bytes, or nothing on failure.
query_dataset() {
  local out used avail
  out="$(timeout 30 zfs list -Hp -o used,avail -- "$1" 2>/dev/null)" || return 1
  read -r used avail <<<"$out"
  [[ "$used" =~ ^[0-9]+$ && "$avail" =~ ^[0-9]+$ ]] || return 1
  printf '%s %s\n' "$used" "$avail"
}

# write_prom <out_file> <assoc-array-name> — atomic write: the tmp file is in
# the same dir (so mv is a rename) with a name node_exporter ignores.
write_prom() {
  local out="$1"
  local -n _m="$2"
  local tmp p="pool=\"${_m[pool]}\"" d="dataset=\"${_m[dataset]}\""
  tmp="$(mktemp "$(dirname "$out")/.fsbackup_zpool.XXXXXX")" || return 1
  if ! cat >"$tmp" <<EOF
# HELP fsbackup_zpool_size_bytes Pool size reported by zpool list (SIZE)
# TYPE fsbackup_zpool_size_bytes gauge
fsbackup_zpool_size_bytes{${p}} ${_m[size]}

# HELP fsbackup_zpool_allocated_bytes Space allocated in the pool (zpool list ALLOC)
# TYPE fsbackup_zpool_allocated_bytes gauge
fsbackup_zpool_allocated_bytes{${p}} ${_m[alloc]}

# HELP fsbackup_zpool_free_bytes Unallocated space in the pool (zpool list FREE)
# TYPE fsbackup_zpool_free_bytes gauge
fsbackup_zpool_free_bytes{${p}} ${_m[free]}

# HELP fsbackup_snapshot_root_used_bytes Space used by the SNAPSHOT_ROOT dataset, all targets and their snapshots included (zfs USED)
# TYPE fsbackup_snapshot_root_used_bytes gauge
fsbackup_snapshot_root_used_bytes{${d}} ${_m[used]}

# HELP fsbackup_snapshot_root_available_bytes Space still available to the SNAPSHOT_ROOT dataset (zfs AVAIL)
# TYPE fsbackup_snapshot_root_available_bytes gauge
fsbackup_snapshot_root_available_bytes{${d}} ${_m[avail]}

# HELP fsbackup_zpool_checked_seconds Unix time this check last ran
# TYPE fsbackup_zpool_checked_seconds gauge
fsbackup_zpool_checked_seconds{${p}} ${_m[checked]}
EOF
  then
    rm -f "$tmp"; return 1
  fi
  chgrp nodeexp_txt "$tmp" 2>/dev/null || true
  chmod 0644 "$tmp"
  mv -fT "$tmp" "$out" || { rm -f "$tmp"; return 1; }
}

# Stop here when sourced (tests); everything below is the actual run.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0
fi

[[ $# -eq 0 ]] || { echo "Usage: $0   (no arguments)" >&2; exit 2; }

. /etc/fsbackup/fsbackup.conf || { echo "cannot read /etc/fsbackup/fsbackup.conf" >&2; exit 2; }
SNAPSHOT_ROOT="${SNAPSHOT_ROOT:-/backup/snapshots}"
NODEEXP_DIR="${NODEEXP_DIR:-/var/lib/prometheus/node-exporter}"   # textfile collector dir (fsbackup.conf)
PROM_OUT="${NODEEXP_DIR}/fsbackup_zpool.prom"

declare -A M
M[dataset]="$(resolve_dataset "$SNAPSHOT_ROOT")"
M[pool]="${ZFS_POOL:-${M[dataset]%%/*}}"
[[ "${M[pool]}" =~ $POOL_RE ]] || { echo "invalid pool name '${M[pool]}' (set ZFS_POOL or SNAPSHOT_ROOT in fsbackup.conf)" >&2; exit 2; }
[[ "${M[dataset]}" =~ $DATASET_RE ]] || { echo "invalid dataset name '${M[dataset]}' for SNAPSHOT_ROOT=${SNAPSHOT_ROOT}" >&2; exit 2; }

if ! read -r M[size] M[alloc] M[free] < <(query_pool "${M[pool]}"); then
  echo "ERROR zpool list failed for pool ${M[pool]}" >&2; exit 1
fi
if ! read -r M[used] M[avail] < <(query_dataset "${M[dataset]}"); then
  echo "ERROR zfs list failed for dataset ${M[dataset]}" >&2; exit 1
fi
M[checked]="$(date +%s)"

write_prom "$PROM_OUT" M || { echo "ERROR cannot write ${PROM_OUT}" >&2; exit 1; }

pct=0
(( M[size] > 0 )) && pct=$(( M[alloc] * 100 / M[size] ))
echo "pool ${M[pool]}: ${pct}% allocated ($(( M[alloc] / 1000000000 ))G of $(( M[size] / 1000000000 ))G); ${M[dataset]} used $(( M[used] / 1000000000 ))G, available $(( M[avail] / 1000000000 ))G"
exit 0
