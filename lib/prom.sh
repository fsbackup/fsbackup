# shellcheck shell=bash
# =============================================================================
# lib/prom.sh — write node_exporter textfile-collector files (.prom) safely.
#
# Sourced by the bin/, s3/ and utils/ scripts that publish metrics. No other
# dependencies, so set -e scripts can source it too.
#
#   prom_write <dest> [owner]
#
# Reads the new contents from stdin and replaces <dest> with them atomically.
#
# Atomic: the temp file is created next to <dest>, so the final mv is a
# rename and the collector sees either the old file or the new one, never a
# partial one. A temp file in /tmp is not enough: /tmp can be a tmpfs or a
# PrivateTmp mount, and then mv copies into <dest> byte by byte. The temp name
# starts with a dot and does not end in .prom, so the collector skips it.
#
# Safe in a shared directory, for root callers too: the textfile dir is
# writable by the nodeexp_txt group and may not be sticky, so another member
# could rename the temp file and put a symlink in its place. Nothing here
# follows the temp path after creating it:
#   - set -C (noclobber) makes the redirection an O_EXCL create, so it never
#     opens an existing file or symlink; the contents go through that one fd;
#   - chmod/chgrp/chown act on /proc/self/fd/3, i.e. the file this call
#     created, whatever its name points to by then.
# chmod is needed even with umask 022: a default ACL on the directory (set by
# utils/fs-nodeexp-fix.sh) would otherwise make the file group-writable.
#
# owner (user[:group]) is applied only when running as root, e.g. so a file a
# root-run script creates can still be replaced by the fsbackup user later.
#
# On failure: prints the reason to stderr, removes the temp file, leaves the
# old <dest> in place and returns 1. Linux-only (/proc), like fsbackup.
# =============================================================================

prom_write() {
  local dest="$1" owner="${2:-}" dir base tmp

  dir="$(dirname -- "$dest")"
  base="$(basename -- "$dest")"
  # -u: only a random name; the O_EXCL create below is what claims it.
  if ! tmp="$(mktemp -u "${dir}/.${base}.XXXXXXXX")"; then
    echo "prom_write: cannot make a temp file name in ${dir}" >&2
    cat >/dev/null
    return 1
  fi

  if ! (
    set -C
    umask 077   # private while it is filled; chmod opens it up afterwards
    exec 3>"$tmp" || exit 1
    cat >&3 || exit 1
    chmod 0644 /proc/self/fd/3 || exit 1
    chgrp nodeexp_txt /proc/self/fd/3 2>/dev/null || true
    if [[ -n "$owner" && "$EUID" -eq 0 ]]; then
      chown "$owner" /proc/self/fd/3 2>/dev/null || true
    fi
  ); then
    rm -f -- "$tmp" 2>/dev/null
    echo "prom_write: cannot write ${tmp}" >&2
    return 1
  fi

  # -T: rename onto <dest> itself. Without it, a symlink to a directory
  # planted at <dest> would receive the file and the metric would silently
  # stop updating.
  if ! mv -fT -- "$tmp" "$dest"; then
    rm -f -- "$tmp" 2>/dev/null
    echo "prom_write: cannot replace ${dest}" >&2
    return 1
  fi
}
