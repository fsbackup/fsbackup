# CLAUDE.md — fsbackup

ZFS-native rsync snapshot backup system for a home lab. Runs bare-metal on the backup server as the `fsbackup` system user under systemd. Snapshots are taken over SSH (or locally), stored as ZFS snapshots, and exported to S3 (weekly/monthly/annual). No Docker, no supercronic.

---

## Repo Layout

```
bin/          Core backup scripts (runner, retention, doctor, provision, install, etc.)
conf/         Config templates (targets.yml.example, fsbackup.conf.example, logrotate.fsbackup)
docs/         User-facing documentation
lib/          Shared shell helpers sourced by bin/, s3/ and utils/ scripts (log.sh, prom.sh)
remote/       Scripts that run ON remote hosts, not the backup server
s3/           S3 export script
systemd/      Systemd unit and timer files
utils/        Manual/administrative utilities (restore, trust-host, target-rename, etc.)
web/          FastAPI + HTMX web UI
```

---

## Key Paths (Live System)

| Purpose | Path |
|---------|------|
| Installed config | `/etc/fsbackup/fsbackup.conf` |
| Targets file | `/etc/fsbackup/targets.yml` |
| DB export env files | `/etc/fsbackup/db/<name>.env` |
| age public key | `/etc/fsbackup/age.pub` |
| age private key | `/etc/fsbackup/age.key` (**NOT on server in production**) |
| AWS credentials | `/var/lib/fsbackup/.aws/credentials` (profile: `fsbackup`) |
| SSH keys | `/var/lib/fsbackup/.ssh/` (id_ed25519_backup + known_hosts) |
| Primary snapshots | `/backup/snapshots/` |
| DB exports | `/backup/exports/` |
| Logs | `/var/log/fsbackup/` (`LOG_DIR`; fsbackup:fsbackup 0750) |
| Log rotation | `/etc/logrotate.d/fsbackup` (from `conf/logrotate.fsbackup`) |
| Node exporter metrics | `/var/lib/prometheus/node-exporter/` (`NODEEXP_DIR`; `root:nodeexp_txt` 3775 + ACL `u:fsbackup:rwx`) |
| Sudoers drop-ins | `/etc/sudoers.d/fsbackup-{provision,schedule,target-rename}` (see Privilege Model) |

**ZFS dataset layout:** `backup/snapshots/<class>/<target>`
- e.g. `backup/snapshots/class1/paperlessngx.db`
- ZFS snapshots: `@daily-YYYY-MM-DD`, `@weekly-YYYY-Www`, `@monthly-YYYY-MM`
- Snapshot contents accessible read-only via `.zfs/snapshot/<name>/`

---

## fsbackup.conf Keys

```bash
SNAPSHOT_ROOT="/backup/snapshots"   # ZFS dataset root = strip leading /
LOG_DIR="/var/log/fsbackup"         # log files; default when unset
NODEEXP_DIR="/var/lib/prometheus/node-exporter"  # textfile collector dir; default when unset
CLASS1_DAILY_SCHEDULE="*-*-* 01:49:00"
CLASS1_WEEKLY_SCHEDULE="Mon *-*-* 02:00:00"
CLASS1_MONTHLY_SCHEDULE="*-*-01 02:00:00"
KEEP_DAILY=14
KEEP_WEEKLY=8
KEEP_MONTHLY=12
S3_BUCKET="fsbackup-snapshots-SUFFIX"
```

Scripts source this with: `. /etc/fsbackup/fsbackup.conf`, then `LOG_DIR="${LOG_DIR:-/var/log/fsbackup}"`.
The web UI reads `LOG_DIR` by parsing the file as text (`_resolve_log_dir()` in `web/main.py`; env `FSBACKUP_LOG_DIR` overrides), so it must be a literal path.
Same for `NODEEXP_DIR` (`_resolve_prom_dir()`; env `PROM_DIR` overrides). Scripts default it with `NODEEXP_DIR="${NODEEXP_DIR:-/var/lib/prometheus/node-exporter}"`;
`set -e` scripts (`fs-db-export.sh`, `fs-trust-host.sh`) read just that key from the conf in a subshell.
The default is the Debian/Ubuntu `prometheus-node-exporter` dir, which the packaged collectors (apt, smartmon, nvme) also write as root via `sponge` — it follows a symlink at its output name, so the dir must keep its sticky bit (installer + `utils/fs-nodeexp-fix.sh` set 3775).

---

## Data Classes

| Class | Description | Schedule |
|-------|-------------|----------|
| class1 | Application data, personal files, DBs | Daily + weekly + monthly |
| class2 | Infrastructure config (docker stacks, nginx, bind, etc.) | Daily + weekly + monthly |
| class3 | Large archives (photos, video libraries, etc.) | Monthly only |

---

## Script Roles

| Script | Location | Called From |
|--------|----------|-------------|
| `fs-runner.sh` | `bin/` | systemd timer (`fsbackup-runner-daily@<class>`, etc.) + web UI (Run, Back up now). One run per class: lock `/var/lib/fsbackup/runner-<class>.lock` (0600); a full run waits, `--target` exits 75, dry runs and root skip it; rsync runs via `without_lock` so leftovers don't keep it |
| `fs-retention.sh` | `bin/` | systemd timer (`fsbackup-retention.timer`) |
| `fs-provision.sh` | `bin/` | manual (create ZFS datasets from targets.yml) |
| `fs-doctor.sh` | `bin/` | systemd timer (`fsbackup-doctor@<class>.timer`) |
| `fs-install.sh` | `bin/` | manual (bare-metal installer; run as root) |
| `fs-schedule-apply.sh` | `bin/` | manual + installer (writes systemd OnCalendar= drop-ins) |
| `fs-schedule-set.sh` | `bin/` | manual + web UI (Configuration > Schedule): set one `CLASS*_SCHEDULE`, then apply |
| `fs-db-export.sh` | `bin/` | systemd timer (`fs-db-export@<name>.timer`); runs as root |
| `fs-logrotate-metric.sh` | `bin/` | systemd timer (`fsbackup-logrotate-metric.timer`, hourly); runs as fsbackup. Stale = non-empty log whose first entry is > 2 days old |
| `fs-scrub-check.sh` | `bin/` | systemd timer (`fsbackup-scrub.timer`); runs as root. `zpool scrub -w`, then fails on any `zpool status` problem |
| `fs-zpool-metric.sh` | `bin/` | systemd timer (`fsbackup-zpool-metric.timer`, every 15 min); runs as fsbackup. `zpool list` + `zfs list` of SNAPSHOT_ROOT → `fsbackup_zpool.prom`; pool = `ZFS_POOL` or the pool holding SNAPSHOT_ROOT (same rule as the scrub check) |
| `fs-restore.sh` | `utils/` | manual only |
| `fs-trust-host.sh` | `utils/` | manual only |
| `fs-target-rename.sh` | `utils/` | manual + web UI (Configuration > Targets > Rename) |
| `fs-export-s3.sh` | `s3/` | systemd timer (`fsbackup-s3-export.timer`) |
| `fsbackup_remote_init.sh` | `remote/` | run ON remote host to set up backup user |
| `fs-prometheus-prebackup.sh`, `fs-victoriametrics-prebackup.sh` | `remote/` | ON the Prometheus/VictoriaMetrics host, as root, from `remote/systemd/{prometheus,victoriametrics}-prebackup.timer` (00:55/00:56): snapshot, relative `current_snapshot` link, prune to `KEEP_SNAPSHOTS` (3). Self-contained (no `lib/log.sh` on remote hosts); installed copies live in `/usr/local/sbin/` and must be redeployed by hand after changes |
| `fs-headscale-prebackup.sh`, `fs-mosquitto-prebackup.sh` | `remote/` | ON the Headscale/Mosquitto host, as root, from `remote/systemd/{headscale,mosquitto}-prebackup.timer` (01:30/01:31): verified copy into `/exports/<app>/` (`root:backup` 0750, file 0640) that the target pulls; previous copy kept on failure. Headscale uses `sqlite3 -readonly … .backup` (needs the sqlite3 CLI), Mosquitto a plain `cp` + header check (its autosave recreates `mosquitto.db` 0600, so ACLs can't work). Same self-contained/redeploy-by-hand rules as above |

---

## Systemd Units

Parameterized by class instance (e.g. `@class1`):

| Unit | Purpose |
|------|---------|
| `fsbackup-runner-daily@.timer` | Daily rsync + ZFS snapshot |
| `fsbackup-runner-weekly@.timer` | Weekly rsync + ZFS snapshot |
| `fsbackup-runner-monthly@.timer` | Monthly rsync + ZFS snapshot |
| `fsbackup-doctor@.timer` | SSH/path health check + orphan scan |
| `fsbackup-retention.timer` | Prune old ZFS snapshots |
| `fsbackup-s3-export.timer` | Encrypt + upload to S3 |
| `fsbackup-scrub.timer` | Monthly ZFS scrub + health check (`fs-scrub-check.sh`, 5th 03:00) |
| `fsbackup-logrotate-metric.timer` | Hourly: `fs-logrotate-metric.sh` (as fsbackup) checks log rotation, writes `fsbackup_logrotate.prom` |
| `fsbackup-zpool-metric.timer` | Every 15 min: `fs-zpool-metric.sh` (as fsbackup) writes pool capacity to `fsbackup_zpool.prom` |
| `fsbackup-web.service` | FastAPI web UI (no timer; persistent) |
| `fs-db-export@.timer` | DB export; instance = env filename in /etc/fsbackup/db/ |

---

## Logging

All log files live in `LOG_DIR` (default `/var/log/fsbackup/`):
`backup-<class>.log` (runner, all types), `retention.log`, `s3-export.log`, `doctor-<class>.log`,
`fs-orphans.log` (orphan events, all classes), `scrub.log` (monthly ZFS scrub, full `zpool status`).

| Destination | Content |
|---|---|
| journald (stdout/stderr) | Run start/end, one line per target result, final summary, all errors/warnings |
| `$LOG_DIR/*.log` | Everything above plus detail: rsync stats, snapshot names, provision output, retention keep/destroy, per-object S3 |

The doctor prints its report to stdout (journald) and also writes it to `doctor-<class>.log`.
Line format everywhere: `<date -Is> [<tag>] <msg>`; errors carry `ERROR `.
Rotation: `/etc/logrotate.d/fsbackup` — daily, 30 kept, `copytruncate`, `dateext` → `<name>.log-YYYYMMDD`, older ones `.gz`.
Units set `SyslogIdentifier=fsbackup-<job>` (templated: `fsbackup-runner-<class>`, `fsbackup-doctor-<class>`).
The fsbackup-user job units have `LogsDirectory=fsbackup` + `LogsDirectoryMode=0750`; never add that to a `User=root` unit (systemd would chown the dir to root).
Root-run scripts (e.g. `fs-scrub-check.sh`): when `EUID` is 0, `lib/log.sh` does every file write (and its `mkdir`) as fsbackup via `setpriv`,
because fsbackup owns `LOG_DIR` and could plant a symlink (`scrub.log -> /etc/shadow`) that a root `>>` or `chown` would follow, or a FIFO that a normal open would block on (hence `dd oflag=nonblock` in root mode, and a regular-file check otherwise).
So root code must never open, create or `chown` anything in `LOG_DIR` itself; just use the helpers. New files stay fsbackup-owned, so logrotate can rotate them.
The web log viewer (`/api/journal/<unit>`) reads the current file + newest uncompressed rotated file, and falls back to `journalctl -u` when a unit has no file yet.
Both Logs tabs open files in `LOG_DIR` only through `_log_fd_open()` (`O_NOFOLLOW` + `O_NONBLOCK`, regular files only); don't add a plain `open()`/`read_text()` of a log path.

---

## Privilege Model

The `fsbackup` user runs most services. Exceptions:
- `fs-db-export@.service`: `User=root` (needs `docker exec`)
- `fsbackup-scrub.service`: `User=root` (`zpool scrub` has no delegation). Lock is `/run/fsbackup-scrub.lock` (0600: flock works on a read-only fd, so a readable lock file would let any user make the scrub skip itself), not `/run/lock`, which is world-writable. The unit has `TimeoutStartSec=2d`, so a hung check fails instead of staying active.
- Runner auto-provisioning: `sudo fs-provision.sh` — `/etc/sudoers.d/fsbackup-provision`.
- Web UI rename target, and orphan dataset deletion (`fs-target-rename.sh --class <c> --from <id> --delete`, refused when the id is in targets.yml): `sudo fs-target-rename.sh …` — `/etc/sudoers.d/fsbackup-target-rename`. The old `fsbackup-zfs-destroy` drop-in (`zfs destroy -r <root>/*/*`) is gone; `fs-install.sh` removes it.
- Web UI schedule edits: `sudo fs-schedule-set.sh <KEY> <OnCalendar>` — `/etc/sudoers.d/fsbackup-schedule`. `fsbackup.conf` is sourced as root, so the script validates key + value itself.
- Sudoers rules: never put wildcards in a command's arguments. sudo-rs (default `sudo` on Ubuntu 26.04) rejects the rule, ignores it and prints a parse error on every sudo call, and in classic sudo `*` also matches `/` and spaces. Scope the rule to a script that validates its own arguments. The web UI recognizes a refusal with `_sudo_refused()` (both sudo implementations' messages).

---

## Coding Conventions

- All scripts: `#!/usr/bin/env bash` + `set -u` + `set -o pipefail` (no `set -e` — errors handled per-iteration)
- Source config at top: `. /etc/fsbackup/fsbackup.conf`, then `LOG_DIR="${LOG_DIR:-/var/log/fsbackup}"`
- Logging: source `lib/log.sh` (`. "$(dirname "$(readlink -f "$0")")/../lib/log.sh"`), call `log_init <basename>`, then
  `log <tag> msg` (file only: detail), `event <tag> msg` (file + stdout: start/end, per-target result, summary),
  `error <tag> msg` (file + stderr, prefixed `ERROR `: errors and warnings), `cmd 2>&1 | log_stream <tag>` (command output to file).
  Never `>>"$LOG_FILE"` directly — the helpers keep the job running if LOG_DIR is unwritable, and drop to fsbackup for the write when run as root.
- Prometheus metrics: write every `.prom` file with `prom_write <dest> [owner] <contents-on-stdin` from `lib/prom.sh`
  (source it like log.sh; scripts that stop when sourced for tests load it via `${BASH_SOURCE[0]}`). It creates the temp file
  next to `<dest>` with an O_EXCL open, sets mode 0644 and group `nodeexp_txt` through the open fd (`/proc/self/fd/3`), then
  `mv -fT`, so the collector never reads a partial file and a name swapped in the group-writable dir can't redirect anything,
  even for root. Never build a temp file in /tmp and `mv` it in (tmpfs/PrivateTmp make that a copy), and never `chmod`/`chgrp`
  a path in the textfile dir. A script that builds its file over a run keeps a private scratch file and ends with
  `prom_write "$PROM_FILE" <"$PROM_TMP"`. A failed write is logged; it never fails the job. The web UI's twin is `_prom_write()`.
  Exception: the `remote/` scripts run on other hosts, where `lib/` is not installed, so they stay self-contained and do their own
  write (temp file in the textfile dir, `mv -fT`). Don't make them source `lib/`.
- Reading a `.prom` file back (runner counters, doctor's scrub check): the textfile dir is writable by fsbackup and the `nodeexp_txt` group (sticky where fs-install.sh or fs-nodeexp-fix.sh set it up; don't count on it), so the contents are untrusted. Read only a regular, non-symlink file under `timeout`; accept only exact `metric{labels} <number>` lines with labels matching the ID charset; never let a read value reach `$(( ))` unvalidated (bash evaluates `a[$(cmd)]` there) and use `10#` for integers; write with `prom_write` (#121).
- AWS CLI calls use `--profile fsbackup`

---

## Web UI (`web/`)

FastAPI + HTMX + Tailwind CDN. `fsbackup-web.service` on `0.0.0.0:8080`.

- `web/.env`: `HOST`, `PORT`, `AUTH_ENABLED`, `AUTH_PASSWORD_HASH` (bcrypt)
- Auth: bcrypt password hash; `/static/` exempt

### Pages

| Route | Description |
|-------|-------------|
| `/` | Dashboard — class status cards |
| `/snapshots` | Filterable snapshot browser; orphan rows highlighted red with inline delete |
| `/logs` | Live tab: log viewer (per-job sections) + Prometheus metrics table. History tab (`?tab=history`): rotated logs in `LOG_DIR` by date per source; `.gz` read in memory, allow-listed source + date only (#115) |
| `/restore` | Restore files from a snapshot |
| `/run` | Trigger runner/doctor per class, or one target of a class (job `target-<class>`; also **Back up now** in Configuration > Targets); retention (preview/prune) and S3 export |
| `/s3` | S3 offsite bucket browser |
| `/configuration` | Tabbed config: Hosts, Targets, Schedule, Volumes & Maintenance |
| `/browse` | Filesystem browser inside a snapshot |

---

## Git / Deployment

- Working repo: `~/projects/fsbackup` (a checkout owned by the deploying user)
- Installed at: `/opt/fsbackup/` — must **not** be writable by `fsbackup` (it has NOPASSWD sudo on scripts there). Installer sets `root:root`; the production rsync deploy leaves it owned by the deploying user — both fine.
- `/etc/fsbackup` has `u:fsbackup:rwx` (web targets.yml editor) **plus the sticky bit** so fsbackup can't replace root-owned `fsbackup.conf`, which root-run scripts source (#105).
- Remote: `git@github.com:fsbackup/fsbackup.git`
- **main is branch-protected** — always branch + PR
- Deploy: `sudo rsync -a --delete --exclude='.git' --exclude='.claude' --exclude='web/.venv' --exclude='web/.env' --exclude='conf/targets.yml' ~/projects/fsbackup/ /opt/fsbackup/`
  (`.claude` holds agent worktrees with other branches' unreviewed code; it must never reach `/opt`.)
- Verify a deploy: `diff -rq -x .git -x .claude -x .venv -x .env -x targets.yml -x __pycache__ ~/projects/fsbackup /opt/fsbackup`
- `conf/targets.yml` is gitignored — never commit it
- Current release: **v2.4.0**

## Known Issues / Open Work

- `grafana.data` rsync fails nightly with exit 24 (`grafana.db-journal` vanishes mid-transfer). Fix: add `--exclude=grafana.db-journal` to target rsync_opts.
- Stale broken symlinks in `/etc/systemd/system/timers.target.wants/` for old v1.x units — harmless, can be cleaned up with `find /etc/systemd/system -xtype l -delete`.
- Every class's doctor run repeats the orphan scan, which covers all classes: each rewrites `fsbackup_orphans.prom` with the same count, and `fs-orphans.log` gets one copy of each orphan per class. Harmless; the per-class metrics are in `fsbackup_doctor_<class>.prom` (the shared `fsbackup_doctor_duration.prom` of v2.3 and earlier is removed by the doctor).
- `#66` — TrueNAS SCALE support (backburner)
