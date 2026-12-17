#!/usr/bin/env python3
"""fsbackup web UI — FastAPI + HTMX + Tailwind"""

import errno
import gzip
import io
import os
import re
import secrets
import shutil
import stat
import subprocess
import tempfile
import threading
import time
import yaml
import zlib
from collections import deque
from contextlib import contextmanager
from datetime import date, datetime, timedelta
from pathlib import Path
from urllib.parse import quote, urlsplit

from dotenv import load_dotenv
load_dotenv(Path(__file__).parent / ".env")

import boto3
from botocore.config import Config as BotoConfig
from botocore.exceptions import BotoCoreError, ClientError

from fastapi import FastAPI, Request, Form, Query
from fastapi.responses import HTMLResponse, PlainTextResponse, RedirectResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from fastapi.templating import Jinja2Templates
from starlette.middleware.sessions import SessionMiddleware

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

SNAPSHOT_ROOT = Path(os.environ.get("SNAPSHOT_ROOT", "/backup/snapshots"))
TARGETS_FILE  = Path(os.environ.get("TARGETS_FILE",  "/etc/fsbackup/targets.yml"))
SCRIPTS_DIR   = Path(os.environ.get("SCRIPTS_DIR",   "/opt/fsbackup"))
FSBACKUP_CONF = Path("/etc/fsbackup/fsbackup.conf")
_DEFAULT_LOG_DIR  = "/var/log/fsbackup"
_DEFAULT_PROM_DIR = "/var/lib/prometheus/node-exporter"


def _conf_value(conf_path: Path, key: str) -> str | None:
    """Return the last `KEY=value` / `KEY="value"` assignment of key in a
    shell-style conf file, or None. The file is parsed as text, never executed:
    comments and blank lines are skipped, an `export ` prefix is allowed, and a
    trailing `# comment` after the value is dropped."""
    value = None
    try:
        text = conf_path.read_text(errors="replace")
    except OSError:
        return None
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("export "):
            line = line[len("export "):].lstrip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, _, v = line.partition("=")
        if k.strip() != key:
            continue
        v = v.strip()
        if v[:1] in ('"', "'") and v[0] in v[1:]:
            v = v[1:v.index(v[0], 1)]          # quoted: up to the closing quote
        else:
            v = v.split("#", 1)[0].strip()     # unquoted: drop a trailing comment
        value = v
    return value


def _conf_path_value(conf_path: Path, key: str) -> Path | None:
    """key from fsbackup.conf (text parse, see _conf_value) if it is a literal
    absolute path, else None — a value using $VAR or `cmd` can't be resolved
    without running the file."""
    val = _conf_value(conf_path, key)
    if val and val.startswith("/") and not any(c in val for c in "$`"):
        return Path(val)
    return None


def _resolve_log_dir(conf_path: Path = FSBACKUP_CONF) -> Path:
    """Directory the job scripts write their logs to (#113), resolved once:
    1. env FSBACKUP_LOG_DIR, if set;
    2. LOG_DIR from fsbackup.conf, if a literal absolute path;
    3. /var/log/fsbackup, the scripts' own default."""
    env = os.environ.get("FSBACKUP_LOG_DIR", "").strip()
    if env:
        return Path(env)
    return _conf_path_value(conf_path, "LOG_DIR") or Path(_DEFAULT_LOG_DIR)


def _resolve_prom_dir(conf_path: Path = FSBACKUP_CONF) -> Path:
    """Node exporter textfile collector dir the job scripts write their .prom
    files to, resolved once:
    1. env PROM_DIR, if set;
    2. NODEEXP_DIR from fsbackup.conf, if a literal absolute path;
    3. /var/lib/prometheus/node-exporter, the scripts' own default (the
       Debian/Ubuntu prometheus-node-exporter package's directory)."""
    env = os.environ.get("PROM_DIR", "").strip()
    if env:
        return Path(env)
    return _conf_path_value(conf_path, "NODEEXP_DIR") or Path(_DEFAULT_PROM_DIR)


_LOG_DIR = _resolve_log_dir()
PROM_DIR = _resolve_prom_dir()


def _prom_write(dest: Path, text: str) -> None:
    """Atomically replace a textfile-collector file (the Python twin of
    prom_write in lib/prom.sh).

    The textfile dir is writable by the nodeexp_txt group, so a fixed temp
    name there could be a planted symlink that a plain write would follow.
    mkstemp creates a new file next to dest with O_EXCL (never an existing
    file or link); its group and mode are set through the open fd; os.replace
    renames it onto dest (replacing a symlink there, not following it).
    Raises on failure and removes the temp file; the old dest stays.
    """
    fd, tmp = tempfile.mkstemp(dir=dest.parent, prefix=f".{dest.name}.")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
            f.flush()
            try:
                import grp
                os.fchown(f.fileno(), -1, grp.getgrnam("nodeexp_txt").gr_gid)
            except (KeyError, OSError):
                pass
            os.fchmod(f.fileno(), 0o644)
        os.replace(tmp, dest)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise

# Retention policy (days) per tier — used to compute expiration dates
RETENTION = {
    "daily":   14,
    "weekly":  8 * 7,
    "monthly": 366,
    "annual":  None,   # never expires
}

TIERS   = ["daily", "weekly", "monthly", "annual"]
CLASSES = ["class1", "class2", "class3"]

# S3
S3_BUCKET  = os.environ.get("S3_BUCKET",  "fsbackup-snapshots-SUFFIX")
S3_PROFILE = os.environ.get("S3_PROFILE", "fsbackup")
S3_REGION  = os.environ.get("S3_REGION",  "us-west-2")
PRESIGN_TTL = 3600  # seconds

# Point boto3 at the fsbackup user's credential store if not already set.
# This allows the app to run as any user (e.g. a developer's own account during dev) as long as
# that user has read ACL on the files.
_aws_creds_dir = "/var/lib/fsbackup/.aws"
os.environ.setdefault("AWS_SHARED_CREDENTIALS_FILE", f"{_aws_creds_dir}/credentials")
os.environ.setdefault("AWS_CONFIG_FILE",              f"{_aws_creds_dir}/config")


def s3_client():
    session = boto3.Session(profile_name=S3_PROFILE)
    return session.client("s3", region_name=S3_REGION, config=BotoConfig(signature_version="s3v4"))

# ---------------------------------------------------------------------------
# App
# ---------------------------------------------------------------------------

SECRET_KEY        = os.environ.get("SECRET_KEY", secrets.token_hex(32))
AUTH_ENABLED      = os.environ.get("AUTH_ENABLED", "true").lower() not in ("false", "0", "no")
AUTH_PASSWORD_HASH = os.environ.get("AUTH_PASSWORD_HASH", "")
# Optional: if set, the login username must also match (in addition to the password).
# Left empty by default for backward compatibility (any username is accepted).
AUTH_USERNAME     = os.environ.get("AUTH_USERNAME", "")
# Mark the session cookie Secure when the UI is served over HTTPS.
SESSION_COOKIE_SECURE = os.environ.get("SESSION_COOKIE_SECURE", "false").lower() in ("true", "1", "yes")
# Reverse-proxy support: comma-separated IPs (or "*") whose X-Forwarded-* headers
# to trust. When set, request.client.host becomes the real client IP — so the
# login throttle buckets per client rather than per proxy. Empty = direct access.
PROXY_TRUSTED_IPS = os.environ.get("PROXY_TRUSTED_IPS", "").strip()

# Login throttling — per client IP, in-memory (single-process app).
LOGIN_MAX_ATTEMPTS = 5     # failures within the window before lockout
LOGIN_WINDOW_SEC   = 300   # rolling window for counting failures
LOGIN_LOCKOUT_SEC  = 300   # lockout duration after the window fills

app = FastAPI(title="fsbackup")
app.mount("/static", StaticFiles(directory=Path(__file__).parent / "static"), name="static")
templates = Jinja2Templates(directory=Path(__file__).parent / "templates")

_PUBLIC_PATHS = {"/login"}
_SAFE_METHODS = {"GET", "HEAD", "OPTIONS", "TRACE"}


def _same_origin(request: Request) -> bool:
    """CSRF guard for state-changing requests: require the Origin (or Referer)
    header's host to match the request's Host header. Browsers set Origin on
    cross-site POSTs, so a forged cross-site submission fails this check. Combined
    with the SameSite=lax session cookie, this blocks CSRF without per-form tokens.
    Requests with neither header are rejected (this is a browser-only UI)."""
    origin = request.headers.get("origin") or request.headers.get("referer")
    if not origin:
        return False
    return urlsplit(origin).netloc == request.headers.get("host", "")


def _safe_next(nxt: str) -> str:
    """Only allow local absolute paths as post-login redirect targets, to prevent
    open redirects via ?next=. Rejects absolute URLs and protocol-relative //host."""
    if nxt and nxt.startswith("/") and not nxt.startswith("//"):
        return nxt
    return "/"


_TARGET_ID_RE = re.compile(r"^[A-Za-z0-9._-]+$")


def _valid_target_id(s: str) -> bool:
    """Target IDs are dataset name components passed to `sudo fs-target-rename.sh`.
    Restrict them to a safe charset (letters, digits, dot, dash, underscore) so a
    crafted value can't traverse to or target an unintended ZFS dataset."""
    return bool(s) and _TARGET_ID_RE.match(s) is not None


# What `sudo -n` prints when it refuses a command (no matching NOPASSWD rule),
# as opposed to the command itself failing. Classic sudo says "a password is
# required" (or "Sorry, user … is not allowed to execute …"); sudo-rs, the
# default sudo on Ubuntu 26.04, says "I'm sorry <user>. I'm afraid I can't
# do that" or "interactive authentication is required".
_SUDO_REFUSED = (
    "a password is required",
    "is not allowed to execute",
    "I'm afraid I can't do that",
    "interactive authentication is required",
)


def _sudo_refused(output: str) -> bool:
    return any(s in output for s in _SUDO_REFUSED)


# Login throttle state — per client IP (monotonic failure timestamps).
_login_lock = threading.Lock()
_login_fails: dict[str, list[float]] = {}


def _client_ip(request: Request) -> str:
    return request.client.host if request.client else "unknown"


def _login_lockout_remaining(ip: str) -> float:
    """Seconds left on this IP's lockout, or 0 if it may attempt a login."""
    now = time.monotonic()
    with _login_lock:
        fails = [t for t in _login_fails.get(ip, []) if now - t < LOGIN_WINDOW_SEC]
        _login_fails[ip] = fails
        if len(fails) >= LOGIN_MAX_ATTEMPTS:
            return max(0.0, LOGIN_LOCKOUT_SEC - (now - fails[-1]))
    return 0.0


def _login_record_failure(ip: str) -> None:
    with _login_lock:
        _login_fails.setdefault(ip, []).append(time.monotonic())


def _login_clear(ip: str) -> None:
    with _login_lock:
        _login_fails.pop(ip, None)


@app.middleware("http")
async def security_gate(request: Request, call_next):
    # CSRF: reject state-changing requests with a missing/foreign Origin.
    if request.method not in _SAFE_METHODS and not _same_origin(request):
        return PlainTextResponse("CSRF check failed", status_code=403)
    # Auth: redirect unauthenticated users to the login page.
    if AUTH_ENABLED and request.url.path not in _PUBLIC_PATHS and not request.url.path.startswith("/static/") and not request.session.get("user"):
        # Keep the query string, so a deep link such as
        # /logs?tab=history&source=backup-class1&date=20260920 survives the
        # login. Quoted, so its & and = stay inside the next parameter;
        # login checks the decoded value with _safe_next.
        target = request.url.path + (f"?{request.url.query}" if request.url.query else "")
        return RedirectResponse(url=f"/login?next={quote(target, safe='/')}", status_code=302)
    response = await call_next(request)
    return response

# SessionMiddleware must be added AFTER security_gate so it is outermost
# (Starlette middleware is LIFO — last added = first executed)
app.add_middleware(
    SessionMiddleware,
    secret_key=SECRET_KEY,
    session_cookie="fsbackup_session",
    max_age=86400,
    same_site="lax",
    https_only=SESSION_COOKIE_SECURE,
)

# Use a custom TemplateResponse wrapper so every render gets `now`
# Starlette 1.0 changed signature to TemplateResponse(request, name, context)
_orig_response = templates.TemplateResponse
def _template_response(name, context, *args, **kwargs):
    context.setdefault("now", datetime.now())
    request = context.get("request")
    return _orig_response(request, name, context, *args, **kwargs)
templates.TemplateResponse = _template_response


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def parse_snapshot_date(tier: str, date_str: str) -> date | None:
    """Parse a snapshot date directory string to a date object."""
    try:
        if tier == "daily":
            return datetime.strptime(date_str, "%Y-%m-%d").date()
        elif tier == "weekly":
            # ISO week: YYYY-Www  e.g. 2025-W03 (matches `date +%G-W%V` in fs-runner.sh)
            year, week = date_str.split("-W")
            return date.fromisocalendar(int(year), int(week), 1)
        elif tier == "monthly":
            return datetime.strptime(date_str, "%Y-%m").date()
        elif tier == "annual":
            return datetime.strptime(date_str, "%Y").date()
    except (ValueError, AttributeError):
        return None


def expiration_date(tier: str, snapshot_date: date | None) -> date | None:
    """Return the date a snapshot expires, or None if it never does."""
    if tier == "annual" or snapshot_date is None:
        return None
    days = RETENTION.get(tier)
    if days is None:
        return None
    return snapshot_date + timedelta(days=days)


def _valid_target_ids() -> set[str]:
    """Return the set of all target IDs currently in targets.yml."""
    targets = load_targets()
    ids: set[str] = set()
    for entries in targets.values():
        if isinstance(entries, list):
            for entry in entries:
                if isinstance(entry, dict) and "id" in entry:
                    ids.add(entry["id"])
    return ids


def list_snapshots(
    tier_filter=None,
    class_filter=None,
    target_filter=None,
    date_filter=None,
    orphan_only: bool = False,
) -> list[dict]:
    """Enumerate ZFS snapshots and return a list of snapshot dicts (v2.0).

    Snapshots are named <type>-<date> (e.g. daily-2026-03-23, weekly-2026-W12).
    Data is accessed via the .zfs/snapshot/ hidden directory on each dataset.
    Each snapshot dict includes is_orphan=True when its target is no longer in targets.yml.
    """
    snapshots = []
    today = date.today()
    zfs_base = str(SNAPSHOT_ROOT).lstrip("/")
    valid_ids = _valid_target_ids()

    try:
        result = subprocess.run(
            ["zfs", "list", "-t", "snapshot", "-r", "-H", "-o", "name", zfs_base],
            capture_output=True, text=True, timeout=10,
        )
        lines = result.stdout.strip().splitlines()
    except Exception:
        return []

    for line in sorted(lines, reverse=True):
        if "@" not in line:
            continue
        dataset, snapname = line.split("@", 1)
        rel = dataset.removeprefix(zfs_base + "/")
        if "/" not in rel:
            continue  # the base dataset itself
        cls, target = rel.split("/", 1)
        if "/" in target:
            continue  # unexpected depth

        if "-" not in snapname:
            continue
        tier, _, date_str = snapname.partition("-")
        if tier not in TIERS:
            continue

        is_orphan = target not in valid_ids

        if orphan_only and not is_orphan:
            continue
        if tier_filter and tier != tier_filter:
            continue
        if class_filter and cls != class_filter:
            continue
        if target_filter and target != target_filter:
            continue
        if date_filter and date_str != date_filter:
            continue

        snap_date = parse_snapshot_date(tier, date_str)
        exp_date  = expiration_date(tier, snap_date)
        expires_soon = (
            exp_date is not None and (exp_date - today).days <= 3
        ) if exp_date else False

        snap_data = SNAPSHOT_ROOT / cls / target / ".zfs" / "snapshot" / snapname
        snapshots.append({
            "tier":         tier,
            "date":         date_str,
            "class":        cls,
            "target":       target,
            "snapshot":     snapname,
            "path":         str(snap_data),
            "dataset_path": str(SNAPSHOT_ROOT / cls / target),
            "snap_date":    snap_date,
            "exp_date":     exp_date,
            "expires_soon": expires_soon,
            "is_orphan":    is_orphan,
        })

    # Orphan datasets with zero snapshots won't appear in zfs list output.
    # Add a synthetic row for each so they're visible and deletable.
    if orphan_only:
        seen_datasets = {s["dataset_path"] for s in snapshots}
        for orphan in list_orphan_datasets():
            dpath = str(SNAPSHOT_ROOT / orphan["class"] / orphan["target"])
            if dpath not in seen_datasets:
                snapshots.append({
                    "tier":         "",
                    "date":         "",
                    "class":        orphan["class"],
                    "target":       orphan["target"],
                    "snapshot":     "",
                    "path":         "",
                    "dataset_path": dpath,
                    "snap_date":    None,
                    "exp_date":     None,
                    "expires_soon": False,
                    "is_orphan":    True,
                })

    return snapshots


def load_targets() -> dict:
    """Load and return the targets YAML, or an empty dict on error."""
    try:
        with open(TARGETS_FILE) as f:
            return yaml.safe_load(f) or {}
    except Exception:
        return {}


def list_orphan_datasets() -> list[dict]:
    """Return dataset dirs whose target ID is not in targets.yml.
    v2.0: SNAPSHOT_ROOT/class/target (depth 2, no tier/date dirs)."""
    valid_ids = _valid_target_ids()
    orphans = []
    if not SNAPSHOT_ROOT.is_dir():
        return orphans
    for cls_dir in sorted(SNAPSHOT_ROOT.iterdir()):
        if not cls_dir.is_dir():
            continue
        for target_dir in sorted(cls_dir.iterdir()):
            if not target_dir.is_dir():
                continue
            if target_dir.name not in valid_ids:
                orphans.append({
                    "class":  cls_dir.name,
                    "target": target_dir.name,
                    "path":   str(target_dir),
                })
    return orphans


# ---------------------------------------------------------------------------
# Job runner (Docker-compatible: direct subprocess, no systemd dependency)
# ---------------------------------------------------------------------------

def _build_job_commands() -> dict[str, list[str]]:
    b = SCRIPTS_DIR / "bin"
    return {
        "runner-class1": [str(b / "fs-runner.sh"), "daily",   "--class", "class1"],
        "runner-class2": [str(b / "fs-runner.sh"), "daily",   "--class", "class2"],
        "runner-class3": [str(b / "fs-runner.sh"), "monthly", "--class", "class3"],
        "doctor-class1": [str(b / "fs-doctor.sh"), "--class", "class1"],
        "doctor-class2": [str(b / "fs-doctor.sh"), "--class", "class2"],
        "doctor-class3": [str(b / "fs-doctor.sh"), "--class", "class3"],
        # System jobs (not per class)
        "retention-dryrun": [str(b / "fs-retention.sh"), "--dry-run"],
        "retention":        [str(b / "fs-retention.sh")],
        "s3-export":        [str(SCRIPTS_DIR / "s3" / "fs-export-s3.sh")],
    }

# Run-page system job keys (subset of _JOB_COMMANDS with no class)
_SYSTEM_JOBS = ["retention-dryrun", "retention", "s3-export"]

# Output lines kept per Run-page job (the scrollable tail under its button).
# The retention preview keeps more: its output is the list of snapshots that
# would be pruned, one "DRY   zfs destroy <snapshot>" line each, and that list
# is the point of the preview. retention.log always has the full list.
_JOB_TAIL_LINES = 20
_JOB_TAIL_LINES_FOR = {"retention-dryrun": 500}

_JOB_COMMANDS = _build_job_commands()
_jobs: dict[str, dict] = {}
_jobs_lock = threading.Lock()


# fs-runner.sh exits 0 even when targets fail (the result is in its metrics), so
# a runner job's outcome comes from its closing summary line.
_RUNNER_SUMMARY_RE = re.compile(r"fs-runner complete: .* failed=([0-9]+)")

# fs-runner.sh --target exits with this when another run of the class holds
# its lock (#139).
_RUNNER_BUSY_RC = 75


def _stream_job(key: str, proc: subprocess.Popen) -> None:
    """Background thread: drain proc stdout/stderr into the job's line buffer."""
    job = _jobs[key]
    is_runner = key.startswith(("runner-", "target-"))
    failed_targets = 0
    for raw in proc.stdout:  # type: ignore[union-attr]
        line = raw.rstrip("\n")
        job["lines"].append(line)
        if is_runner and (m := _RUNNER_SUMMARY_RE.search(line)):
            failed_targets = int(m.group(1))
    proc.wait()
    with _jobs_lock:
        job["rc"]       = proc.returncode
        job["status"]   = "done" if proc.returncode == 0 and not failed_targets else "failed"
        job["ended_at"] = datetime.now()


def _start_job(key: str, cmd: list[str], **extra) -> None:
    """Start cmd as the Run-page job `key` (raises if it can't be spawned).
    extra is stored in the job dict, e.g. target= for a single-target run."""
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
    )
    with _jobs_lock:
        _jobs[key] = {
            "status":     "running",
            "rc":         None,
            "started_at": datetime.now(),
            "ended_at":   None,
            "lines":      deque(maxlen=_JOB_TAIL_LINES_FOR.get(key, _JOB_TAIL_LINES)),
            **extra,
        }
    threading.Thread(target=_stream_job, args=(key, proc), daemon=True).start()


def _job_running(key: str) -> bool:
    return _jobs.get(key, {}).get("status") == "running"


def _job_status(key: str) -> str:
    job = _jobs.get(key)
    return job["status"] if job else "idle"


def _job_tail(key: str) -> list[str]:
    job = _jobs.get(key)
    return list(job["lines"]) if job else []


def _class_target_ids(cls: str) -> list[str]:
    """Target ids of one class in targets.yml, in file order."""
    targets = load_targets()
    entries = targets.get(cls) if isinstance(targets, dict) else None
    if not isinstance(entries, list):
        return []
    return [e["id"] for e in entries
            if isinstance(e, dict) and isinstance(e.get("id"), str) and _valid_target_id(e["id"])]


def _run_state() -> dict:
    """Statuses and output tails of every Run-page job (page + status poller)."""
    units = {}
    for cls in CLASSES:
        target_job = _jobs.get(f"target-{cls}") or {}
        units[cls] = {
            "runner":    _job_status(f"runner-{cls}"),
            "doctor":    _job_status(f"doctor-{cls}"),
            "target":    _job_status(f"target-{cls}"),
            "target_id": target_job.get("target", ""),
        }
    keys = list(_JOB_COMMANDS) + [f"target-{cls}" for cls in CLASSES]
    return {
        "units":  units,
        "system": {key: _job_status(key) for key in _SYSTEM_JOBS},
        "tails":  {key: _job_tail(key) for key in keys},
    }


# ---------------------------------------------------------------------------
# Auth
# ---------------------------------------------------------------------------

@app.get("/login", response_class=HTMLResponse)
async def login_page(request: Request, next: str = "/"):
    safe_next = _safe_next(next)
    if request.session.get("user"):
        return RedirectResponse(url=safe_next, status_code=302)
    return templates.TemplateResponse("login.html", {"request": request, "next": safe_next, "error": ""})


@app.post("/login", response_class=HTMLResponse)
async def login_submit(request: Request, username: str = Form(...), password: str = Form(...), next: str = Form(default="/")):
    import bcrypt
    safe_next = _safe_next(next)
    ip = _client_ip(request)

    remaining = _login_lockout_remaining(ip)
    if remaining > 0:
        return templates.TemplateResponse("login.html", {
            "request": request, "next": safe_next,
            "error": f"Too many failed attempts. Try again in {int(remaining) + 1}s.",
        })

    ok = False
    if AUTH_PASSWORD_HASH:
        try:
            pw_ok = bcrypt.checkpw(password.encode(), AUTH_PASSWORD_HASH.encode())
        except Exception:
            pw_ok = False
        # If AUTH_USERNAME is set, the username must match too (constant-time).
        user_ok = (not AUTH_USERNAME) or secrets.compare_digest(username, AUTH_USERNAME)
        ok = pw_ok and user_ok

    if ok:
        _login_clear(ip)
        request.session["user"] = username
        return RedirectResponse(url=safe_next, status_code=302)

    _login_record_failure(ip)
    return templates.TemplateResponse("login.html", {"request": request, "next": safe_next, "error": "Invalid username or password."})


@app.get("/logout")
async def logout(request: Request):
    request.session.clear()
    return RedirectResponse(url="/login", status_code=302)


# ---------------------------------------------------------------------------
# Pages
# ---------------------------------------------------------------------------

@app.get("/", response_class=HTMLResponse)
async def dashboard(request: Request):
    # Class runner status from prom files
    class_status = {}
    for cls in CLASSES:
        status = "unknown"
        try:
            prom = PROM_DIR / f"fsbackup_runner_{cls}.prom"
            if prom.exists():
                for line in prom.read_text(errors="replace").splitlines():
                    if line.startswith("fsbackup_runner_last_exit_code{"):
                        status = "ok" if line.split()[-1] == "0" else "error"
                        break
        except Exception:
            pass
        class_status[cls] = status

    return templates.TemplateResponse("index.html", {
        "request":      request,
        "class_status": class_status,
        "s3_status":    _parse_s3_status(),
    })


@app.get("/snapshots", response_class=HTMLResponse)
async def snapshots_page(
    request: Request,
    tier: str = "daily",
    cls: str = "",
    target: str = "",
    snap_date: str = "",
    no_date: str = "",
    orphan_only: str = "",
):
    show_orphan_only = orphan_only == "1"
    # In orphan view: clear tier/date filters so all snapshots for orphan datasets are shown
    if show_orphan_only:
        tier = ""
        snap_date = ""
    today_str = date.today().strftime("%Y-%m-%d")
    if not snap_date and tier == "daily" and not no_date:
        snap_date = today_str

    snaps = list_snapshots(
        tier_filter=tier or None,
        class_filter=cls or None,
        target_filter=target or None,
        date_filter=snap_date or None,
        orphan_only=show_orphan_only,
    )
    # Unique values for filter dropdowns
    all_targets = sorted({s["target"] for s in list_snapshots()})
    # Available dates for the selected tier (for the date picker datalist)
    tier_dates = sorted(
        {s["date"] for s in list_snapshots(tier_filter=tier or None)},
        reverse=True,
    ) if tier else []
    # Count orphan datasets for badge
    orphan_count = len(list_orphan_datasets())

    return templates.TemplateResponse("snapshots.html", {
        "request":       request,
        "snapshots":     snaps,
        "tiers":         TIERS,
        "classes":       CLASSES,
        "all_targets":   all_targets,
        "tier_dates":    tier_dates,
        "filter_tier":   tier,
        "filter_class":  cls,
        "filter_target": target,
        "filter_date":   snap_date,
        "today_str":     today_str,
        "orphan_only":   show_orphan_only,
        "orphan_count":  orphan_count,
    })


@app.get("/targets")
async def targets_page(saved: str = ""):
    """The targets list lives on Configuration → Targets (#127); this old URL
    redirects there so bookmarks keep working."""
    url = "/configuration?tab=targets" + ("&saved=1" if saved == "1" else "")
    return RedirectResponse(url=url, status_code=303)


@app.get("/targets/edit", response_class=HTMLResponse)
async def targets_edit_page(request: Request):
    try:
        content = TARGETS_FILE.read_text()
    except Exception as e:
        content = f"# Could not read {TARGETS_FILE}: {e}\n"
    return templates.TemplateResponse("targets_edit.html", {
        "request": request,
        "content": content,
        "error":   "",
    })


@app.post("/targets/edit", response_class=HTMLResponse)
async def targets_edit_submit(request: Request, content: str = Form(...)):
    error = ""
    try:
        parsed = yaml.safe_load(content)
        if parsed is not None and not isinstance(parsed, dict):
            error = "Top-level structure must be a YAML mapping (class1/class2/class3 keys)."
    except yaml.YAMLError as e:
        # Extract line/column from the mark if available
        mark = getattr(e, "problem_mark", None)
        problem = getattr(e, "problem", None) or str(e)
        if mark is not None:
            error = f"Line {mark.line + 1}, column {mark.column + 1}: {problem}"
        else:
            error = str(e)

    if not error:
        tmp = TARGETS_FILE.with_suffix(".yml.tmp")
        try:
            tmp.write_text(content)
            os.replace(tmp, TARGETS_FILE)
        except Exception as e:
            error = f"Failed to write file: {e}"

    if error:
        return templates.TemplateResponse("targets_edit.html", {
            "request": request,
            "content": content,
            "error":   error,
        })

    return RedirectResponse(url="/configuration?tab=targets&saved=1", status_code=303)


@app.get("/browse", response_class=HTMLResponse)
async def browse_page(request: Request, path: str = ""):
    """File browser: list directory contents at path within a snapshot."""
    entries = []
    error   = None
    browse_path = None

    if path:
        # Safety: resolve symlinks/.. first, then require the real path to be
        # under SNAPSHOT_ROOT (a bare relative_to() check is lexical and lets
        # ../ escape the root).
        browse_path = Path(path).resolve()
        if not browse_path.is_relative_to(SNAPSHOT_ROOT):
            error = "Path is outside snapshot root."
            browse_path = None

    if browse_path and browse_path.is_dir():
        for entry in sorted(browse_path.iterdir(), key=lambda e: (e.is_file(), e.name)):
            stat = entry.stat(follow_symlinks=False)
            entries.append({
                "name":    entry.name,
                "path":    str(entry),
                "is_dir":  entry.is_dir(),
                "size":    stat.st_size if entry.is_file() else None,
                "mtime":   datetime.fromtimestamp(stat.st_mtime).strftime("%Y-%m-%d %H:%M"),
            })
    elif browse_path:
        error = f"Not a directory: {path}"

    # Build breadcrumb from path
    breadcrumbs = []
    if browse_path:
        parts = browse_path.parts
        snap_parts = SNAPSHOT_ROOT.parts
        rel_parts = parts[len(snap_parts):]
        for i, part in enumerate(rel_parts):
            crumb_path = SNAPSHOT_ROOT.joinpath(*rel_parts[:i+1])
            breadcrumbs.append({"name": part, "path": str(crumb_path)})

    return templates.TemplateResponse("browse.html", {
        "request":     request,
        "entries":     entries,
        "current_path": str(browse_path) if browse_path else "",
        "parent_path": str(browse_path.parent) if browse_path and str(browse_path.parent) != str(browse_path) else "",
        "breadcrumbs": breadcrumbs,
        "error":       error,
        "snapshot_root": str(SNAPSHOT_ROOT),
    })


@app.get("/restore", response_class=HTMLResponse)
async def restore_page(request: Request, snapshot_path: str = "", dest: str = ""):
    snapshots = list_snapshots()
    return templates.TemplateResponse("restore.html", {
        "request":       request,
        "snapshots":     snapshots,
        "remote_hosts":  _restore_remote_hosts(),
        "snapshot_path": snapshot_path,
        "dest":          dest,
        "tiers":         TIERS,
        "classes":       CLASSES,
    })


# Remote account on source hosts (same as fs-runner.sh / fs-restore.sh)
BACKUP_SSH_USER = "backup"

# Remote restore destination: absolute path, conservative charset, no '..'.
_REMOTE_PATH_RE = re.compile(r"^/[A-Za-z0-9._/+@=-]*$")
_RESTORE_SSH = "ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10"


def _restore_remote_hosts() -> list[str]:
    """Remote hosts a snapshot can be pushed to: hosts from targets.yml whose SSH
    host key is trusted (the push runs as backup@<host>, like the runner's pull)."""
    hosts: list[str] = []
    for class_targets in load_targets().values():
        for t in class_targets:
            h = t.get("host", "")
            if h and h not in hosts:
                hosts.append(h)
    return [h for h in hosts
            if not _is_local_host(h) and _host_key_status(h)["trusted"]]


@app.post("/api/run/restore", response_class=HTMLResponse)
async def api_restore(
    request: Request,
    snapshot_path: str = Form(default=""),
    target:        str = Form(default="local"),   # "local" or "remote"
    dest:          str = Form(default=""),
    to_host:       str = Form(default=""),
    to_path:       str = Form(default=""),
    dry_run:       str = Form(default=""),
):
    """
    Run rsync to restore a snapshot directory (or a subdirectory of one).
    snapshot_path: path inside SNAPSHOT_ROOT (e.g. .../.zfs/snapshot/daily-2026-03-23[/sub/dir])
    target=local:  dest is a path on this server
    target=remote: pushed to backup@to_host:to_path (a trusted host from targets.yml);
                   only writes where the remote backup user can, e.g. /var/tmp/...
    dry_run: "1" if dry run (preview only)
    """
    is_dry = dry_run == "1"
    remote = target == "remote"
    to_host, to_path = to_host.strip(), to_path.strip()
    error = ""
    output = ""
    destination = ""

    if not snapshot_path:
        error = "Snapshot path is required."
    elif remote:
        if to_host not in _restore_remote_hosts():
            error = "Remote host must be a host from targets.yml with a trusted SSH key (Configuration → Hosts)."
        elif (not _REMOTE_PATH_RE.match(to_path) or to_path == "/"
              or ".." in to_path.split("/")):
            error = "Remote path must be absolute, use only letters, digits and . _ / + @ = -, and contain no '..'."
        else:
            destination = f"{BACKUP_SSH_USER}@{to_host}:{to_path.rstrip('/')}/"
    elif not dest:
        error = "Destination path is required."
    else:
        destination = dest + "/"

    if not error:
        snap = Path(snapshot_path)
        # Safety: must be within SNAPSHOT_ROOT
        try:
            resolved = snap.resolve()
            if not resolved.is_relative_to(SNAPSHOT_ROOT):
                error = f"Snapshot path must be within {SNAPSHOT_ROOT}"
            elif not resolved.is_dir():
                error = f"Snapshot directory not found: {snapshot_path}"
        except Exception as e:
            error = str(e)

    if not error:
        cmd = ["rsync", "-a", "--stats"]
        if is_dry:
            cmd += ["--dry-run", "--itemize-changes"]
        if remote:
            # --mkpath creates the remote directory without a remote shell command
            cmd += ["--mkpath", "-e", _RESTORE_SSH]
        cmd += [str(resolved) + "/", destination]
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
            output = r.stdout + r.stderr
            if r.returncode != 0:
                error = (output.strip() + "\n\n" if output.strip() else "") + f"rsync exited with code {r.returncode}"
                output = ""
        except subprocess.TimeoutExpired:
            error = "rsync timed out (>120s). For large restores use the command line (utils/fs-restore.sh)."
        except Exception as e:
            error = str(e)

    return templates.TemplateResponse("partials/restore_result.html", {
        "request":     request,
        "error":       error,
        "output":      output,
        "is_dry":      is_dry,
        "destination": destination.rstrip("/"),
    })


@app.get("/run", response_class=HTMLResponse)
async def run_page(request: Request):
    return templates.TemplateResponse("run.html", {
        "request":       request,
        **_run_state(),
        "classes":       CLASSES,
        "class_targets": {cls: _class_target_ids(cls) for cls in CLASSES},
        "run_types":     {cls: _JOB_COMMANDS[f"runner-{cls}"][1] for cls in CLASSES},
    })


@app.get("/api/run/status", response_class=HTMLResponse)
async def api_run_status(request: Request):
    """Return live status badges + output tails for all run-page jobs (HTMX polling target)."""
    return templates.TemplateResponse("partials/run_status.html", {
        "request": request,
        **_run_state(),
    })


@app.get("/utilities", response_class=HTMLResponse)
async def utilities_page(request: Request):
    return templates.TemplateResponse("utilities.html", {"request": request})


# ---------------------------------------------------------------------------
# Orphan dataset cleanup (called from the Snapshots view)
# ---------------------------------------------------------------------------

@app.post("/api/orphans/delete", response_class=HTMLResponse)
async def api_orphans_delete(
    request: Request,
    paths: list[str] = Form(...),
    orphan_only: str = Form(default=""),
):
    """Delete selected orphan dataset directories and return updated snapshot rows."""
    errors: list[str] = []
    deleted: list[str] = []
    # Read once per request: a target added to targets.yml after the page was
    # loaded is no longer an orphan, and its history must not be destroyed.
    target_ids = _valid_target_ids()
    script = SCRIPTS_DIR / "utils" / "fs-target-rename.sh"

    # Deduplicate paths (multiple snapshot rows may map to the same dataset)
    seen: set[str] = set()
    for raw_path in paths:
        p = Path(raw_path).resolve()
        if str(p) in seen:
            continue
        seen.add(str(p))
        # Safety: must be under SNAPSHOT_ROOT, exactly 2 levels deep (class/target)
        in_allowed = p.is_relative_to(SNAPSHOT_ROOT)
        depth = len(p.parts) - len(SNAPSHOT_ROOT.parts)
        cls, target = p.parent.name, p.name
        if (not in_allowed or depth != 2
                or not _valid_target_id(cls) or not _valid_target_id(target)):
            errors.append(f"Refused: {raw_path}")
            continue
        if target in target_ids:
            errors.append(f"{target}: refused — it is a target in targets.yml, not an orphan")
            continue
        # ZFS datasets must be destroyed with `zfs destroy -r`, not rmtree, and
        # that needs root. fs-target-rename.sh --delete destroys
        # SNAPSHOT_ROOT/<class>/<id> after validating both names, through the
        # fsbackup-target-rename sudoers drop-in. (Orphan delete used to have
        # its own `zfs destroy -r <root>/*/*` rule: broader, since `*` also
        # matches "/", and sudo-rs rejects wildcards in arguments.)
        try:
            r = subprocess.run(
                ["sudo", "-n", str(script), "--class", cls, "--from", target, "--delete"],
                capture_output=True, text=True, timeout=300,
            )
            output = (r.stdout + r.stderr).strip()
            if r.returncode == 0:
                deleted.append(str(p))
            elif _sudo_refused(output):
                errors.append(f"{target}: sudo not permitted — add the fsbackup-target-rename "
                              "sudoers drop-in (see fs-install.sh)")
            else:
                errors.append(f"{target}: " + (output.splitlines()[-1] if output
                                               else f"fs-target-rename.sh exited {r.returncode}"))
        except subprocess.TimeoutExpired:
            errors.append(f"{target}: fs-target-rename.sh timed out after 300s")
        except Exception as e:
            errors.append(f"{target}: {e}")

    # Update orphan metric immediately so alerting reflects the deletion
    if deleted:
        try:
            remaining = list_orphan_datasets()
            count = len(remaining)
            _prom_write(
                PROM_DIR / "fsbackup_orphans.prom",
                "# HELP fsbackup_orphan_snapshots_total Datasets under SNAPSHOT_ROOT whose target is not in targets.yml\n"
                "# TYPE fsbackup_orphan_snapshots_total gauge\n"
                f"fsbackup_orphan_snapshots_total {count}\n",
            )
        except Exception:
            pass  # non-fatal — metric self-corrects on next doctor run

    show_orphan_only = orphan_only == "1"
    snaps = list_snapshots(orphan_only=show_orphan_only)
    return _template_response("partials/snapshot_rows.html", {
        "request":        request,
        "snapshots":      snaps,
        "orphan_only":    show_orphan_only,
        "deleted":        deleted,
        "errors":         errors,
    })


# ---------------------------------------------------------------------------
# Logs page
# ---------------------------------------------------------------------------

# Log sections shown on /logs — (unit_key, label, log_filename in _LOG_DIR).
# /api/journal/<unit_key> reads the file (see _unit_log_file) and falls back to
# journalctl for a real unit whose file doesn't exist yet.
_LOG_SECTIONS = [
    ("fsbackup-runner-daily@class1.service",   "Backup — class1",   "backup-class1.log"),
    ("fsbackup-runner-daily@class2.service",   "Backup — class2",   "backup-class2.log"),
    ("fsbackup-runner-daily@class3.service",   "Backup — class3",   "backup-class3.log"),
    ("fsbackup-s3-export.service",             "S3 export",         "s3-export.log"),
    ("fsbackup-retention.service",             "Retention",         "retention.log"),
    ("fsbackup-doctor@class1.service",         "Doctor — class1",   "doctor-class1.log"),
    ("fsbackup-doctor@class2.service",         "Doctor — class2",   "doctor-class2.log"),
    ("fsbackup-doctor@class3.service",         "Doctor — class3",   "doctor-class3.log"),
    ("fsbackup-scrub.service",                 "ZFS scrub",         "scrub.log"),
    ("fs-orphans",                             "Orphans",           "fs-orphans.log"),
]


def _humanize_age(ts: int) -> tuple[str, str]:
    """Return (relative string, absolute formatted) for a Unix timestamp."""
    if ts <= 0:
        return "never", "—"
    dt  = datetime.fromtimestamp(ts)
    age = datetime.now() - dt
    if age.days > 0:
        rel = f"{age.days}d ago"
    elif age.seconds >= 3600:
        rel = f"{age.seconds // 3600}h ago"
    elif age.seconds >= 60:
        rel = f"{age.seconds // 60}m ago"
    else:
        rel = "just now"
    return rel, dt.strftime("%Y-%m-%d %H:%M")


def _humanize_bytes(n: int) -> str:
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if n < 1024 or unit == "TiB":
            return f"{n:.1f} {unit}" if unit != "B" else f"{n} B"
        n //= 1024
    return str(n)


def _parse_s3_status() -> dict | None:
    """Parse fsbackup_s3.prom and return a human-readable status dict, or None if absent."""
    prom = PROM_DIR / "fsbackup_s3.prom"
    if not prom.exists():
        return None
    raw: dict[str, str] = {}
    try:
        for line in prom.read_text(errors="replace").splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if len(parts) < 2:
                continue
            metric = parts[0].split("{")[0]
            raw[metric] = parts[1]
    except Exception:
        return None
    try:
        exit_code    = int(float(raw.get("fsbackup_s3_last_exit_code",   "1")))
        last_ts      = int(float(raw.get("fsbackup_s3_last_success",     "0")))
        uploaded     = int(float(raw.get("fsbackup_s3_uploaded_total",   "0")))
        skipped      = int(float(raw.get("fsbackup_s3_skipped_total",    "0")))
        failed       = int(float(raw.get("fsbackup_s3_failed_total",     "0")))
        bytes_total  = int(float(raw.get("fsbackup_s3_bytes_total",      "0")))
        duration     = int(float(raw.get("fsbackup_s3_duration_seconds", "0")))
    except (ValueError, TypeError):
        return None
    last_run, last_run_fmt = _humanize_age(last_ts)
    dur_str = f"{duration // 60}m {duration % 60}s" if duration >= 60 else f"{duration}s"
    return {
        "status":       "ok" if exit_code == 0 else "error",
        "last_run":     last_run,
        "last_run_fmt": last_run_fmt,
        "uploaded":     uploaded,
        "skipped":      skipped,
        "failed":       failed,
        "bytes":        _humanize_bytes(bytes_total),
        "duration":     dur_str,
    }


def _parse_prom_files() -> list[dict]:
    """Read all fsbackup*.prom files and return parsed metric rows."""
    rows: list[dict] = []
    try:
        prom_files = sorted(PROM_DIR.glob("fsbackup*.prom"))
    except Exception:
        return rows

    for pf in prom_files:
        try:
            text = pf.read_text(errors="replace")
        except Exception:
            continue
        help_map: dict[str, str] = {}
        for line in text.splitlines():
            line = line.strip()
            if line.startswith("# HELP"):
                parts = line.split(None, 3)
                if len(parts) == 4:
                    help_map[parts[2]] = parts[3]
            elif line and not line.startswith("#"):
                # metric{labels} value [timestamp]
                parts = line.split()
                if not parts:
                    continue
                raw_name = parts[0]
                value    = parts[1] if len(parts) > 1 else ""
                # split name and labels
                if "{" in raw_name:
                    metric_name = raw_name[:raw_name.index("{")]
                    labels_str  = raw_name[raw_name.index("{")+1:raw_name.rindex("}")]
                else:
                    metric_name = raw_name
                    labels_str  = ""
                rows.append({
                    "metric":  metric_name,
                    "labels":  labels_str,
                    "value":   value,
                    "help":    help_map.get(metric_name, ""),
                    "file":    pf.name,
                })
    return rows


@app.get("/logs", response_class=HTMLResponse)
async def logs_page(
    request: Request,
    tab: str = "live",
    source: str = "",
    day: str = Query("", alias="date"),
):
    """Logs page. tab=live (default): live-tail panels + metrics. tab=history:
    rotated log files by date (#115); source/date preselect a file (deep link).
    Invalid source/date values are ignored here — the API endpoints reject them."""
    if tab != "history":
        return _template_response("logs.html", {
            "request":      request,
            "tab":          "live",
            "log_sections": _LOG_SECTIONS,
            "metrics":      _parse_prom_files(),
            "prom_dir":     str(PROM_DIR),
        })

    found, dir_error = _history_scan()
    if source not in _HISTORY_SOURCES:
        source = ""
    if not source or not _valid_history_day(day):
        day = ""
    groups = [
        {
            "name":    group,
            "sources": [
                {"key": key, "short": meta["short"], "count": len(found.get(key, []))}
                for key, meta in _HISTORY_SOURCES.items() if meta["group"] == group
            ],
        }
        for group in _HISTORY_GROUP_ORDER
    ]
    return _template_response("logs.html", {
        "request":        request,
        "tab":            "history",
        "history_groups": groups,
        "history_source": source,
        "history_day":    day,
        "history_error":  dir_error,
        "log_dir":        str(_LOG_DIR),
    })


# ---------------------------------------------------------------------------
# Configuration page
# ---------------------------------------------------------------------------

def _s3_bucket_stats() -> dict | None:
    """List all objects in the S3 bucket and return total count and size."""
    try:
        s3 = s3_client()
        paginator = s3.get_paginator("list_objects_v2")
        total_size  = 0
        total_count = 0
        for page in paginator.paginate(Bucket=S3_BUCKET):
            for obj in page.get("Contents", []):
                total_size  += obj["Size"]
                total_count += 1
        return {"size": total_size, "count": total_count, "fmt_size": _humanize_bytes(total_size)}
    except Exception:
        return None


# Runner timers — OnCalendar driven by CLASS*_SCHEDULE in fsbackup.conf
_RUNNER_SCHEDULES = [
    ("Daily backup — class1",   "fsbackup-runner-daily@class1",   "CLASS1_DAILY_SCHEDULE"),
    ("Weekly backup — class1",  "fsbackup-runner-weekly@class1",  "CLASS1_WEEKLY_SCHEDULE"),
    ("Monthly backup — class1", "fsbackup-runner-monthly@class1", "CLASS1_MONTHLY_SCHEDULE"),
    ("Daily backup — class2",   "fsbackup-runner-daily@class2",   "CLASS2_DAILY_SCHEDULE"),
    ("Weekly backup — class2",  "fsbackup-runner-weekly@class2",  "CLASS2_WEEKLY_SCHEDULE"),
    ("Monthly backup — class2", "fsbackup-runner-monthly@class2", "CLASS2_MONTHLY_SCHEDULE"),
    ("Monthly backup — class3", "fsbackup-runner-monthly@class3", "CLASS3_MONTHLY_SCHEDULE"),
]

# Same character set fs-schedule-set.sh enforces (it re-validates as root).
_SCHEDULE_RE = re.compile(r"^[A-Za-z0-9*:,./~ -]{1,64}$")


def _load_schedule() -> list[dict]:
    """Build timer schedule from fsbackup.conf (runner timers) and static timer values."""
    conf_vars: dict[str, str] = {}
    try:
        for line in Path("/etc/fsbackup/fsbackup.conf").read_text().splitlines():
            stripped = line.strip()
            # Skip blank lines and comments (including commented-out assignments)
            if not stripped or stripped.startswith("#"):
                continue
            if "=" not in stripped:
                continue
            key, _, val = stripped.partition("=")
            conf_vars[key.strip()] = val.strip().strip('"')
    except Exception:
        pass

    entries: list[dict] = []

    for label, unit, conf_key in _RUNNER_SCHEDULES:
        schedule = conf_vars.get(conf_key, "")
        entries.append({
            "label":    label,
            "unit":     unit,
            "schedule": schedule if schedule else "(disabled)",
            "enabled":  bool(schedule),
            "source":   "fsbackup.conf",
            "conf_key": conf_key,
        })

    # Fixed timers — schedules defined in systemd unit files
    for label, unit, schedule in [
        ("Doctor — class1",    "fsbackup-doctor@class1",      "*-*-* 02:05"),
        ("Doctor — class2",    "fsbackup-doctor@class2",      "*-*-* 02:05"),
        ("Doctor — class3",    "fsbackup-doctor@class3",      "*-*-* 02:05"),
        ("S3 export",          "fsbackup-s3-export",          "*-*-* 04:30"),
        ("Retention (prune)",  "fsbackup-retention",          "*-*-* 06:00"),
        ("ZFS pool scrub",     "fsbackup-scrub",              "*-*-05 03:00"),
        ("Logrotate metric",   "fsbackup-logrotate-metric",   "daily"),
    ]:
        entries.append({
            "label":    label,
            "unit":     unit,
            "schedule": schedule,
            "enabled":  True,
            "source":   "timer unit",
        })

    return entries


def _check_calendar(expr: str) -> tuple[bool, str]:
    """Validate an OnCalendar expression with systemd-analyze.
    Returns (ok, detail) — detail is the next elapse on success, else the error."""
    try:
        r = subprocess.run(["systemd-analyze", "calendar", expr],
                           capture_output=True, text=True, timeout=5)
    except Exception as e:
        return False, str(e)
    if r.returncode != 0:
        return False, (r.stderr.strip() or "invalid OnCalendar expression")
    for line in r.stdout.splitlines():
        if line.strip().startswith("Next elapse:"):
            return True, line.split(":", 1)[1].strip()
    return True, ""


@app.post("/api/config/schedule", response_class=HTMLResponse)
async def api_config_schedule(
    request:  Request,
    conf_key: str = Form(...),
    schedule: str = Form(...),
):
    """Set one runner schedule: fs-schedule-set.sh (via sudo) rewrites
    fsbackup.conf and runs fs-schedule-apply.sh to update the timer drop-ins."""
    schedule = " ".join(schedule.split())   # collapse stray whitespace
    error = ""
    saved = ""
    output = ""

    current = {e["conf_key"]: e for e in _load_schedule() if e.get("conf_key")}
    if conf_key not in current:
        error = f"Unknown schedule: {conf_key}"
    elif not current[conf_key]["enabled"]:
        error = f"{conf_key} is disabled — enable new schedules from the console"
    elif not _SCHEDULE_RE.match(schedule):
        error = "Schedule may only contain letters, digits, spaces and * : , . / ~ -"
    else:
        ok, detail = _check_calendar(schedule)
        if not ok:
            error = f"Not a valid OnCalendar expression: {detail}"
        else:
            script = SCRIPTS_DIR / "bin" / "fs-schedule-set.sh"
            try:
                r = subprocess.run(["sudo", "-n", str(script), conf_key, schedule],
                                   capture_output=True, text=True, timeout=30)
                output = (r.stdout + r.stderr).strip()
                if r.returncode == 0:
                    saved = f"{current[conf_key]['label']} → {schedule}"
                    if detail:
                        saved += f" (next run {detail})"
                else:
                    error = output.splitlines()[-1] if output else f"fs-schedule-set.sh exited {r.returncode}"
                    if _sudo_refused(output):
                        error = "sudo not permitted — add the fsbackup-schedule sudoers drop-in (see fs-install.sh)"
            except Exception as e:
                error = str(e)

    return templates.TemplateResponse("partials/schedule_table.html", {
        "request":  request,
        "schedule": _load_schedule(),
        "error":    error,
        "saved":    saved,
        "output":   output,
    })


def _disk_info(path: Path) -> dict:
    """Return df-style info for a path: total, used, free (bytes), and pct_used.

    For ZFS paths, uses `zfs list -Hp -o used,avail` which returns accurate
    pool-level stats. Falls back to statvfs for non-ZFS paths.
    """
    zfs_base = str(path).lstrip("/")
    try:
        r = subprocess.run(
            ["zfs", "list", "-Hp", "-o", "used,avail", zfs_base],
            capture_output=True, text=True, timeout=5,
        )
        if r.returncode == 0:
            parts = r.stdout.strip().split()
            used, free = int(parts[0]), int(parts[1])
            total = used + free
            pct   = round(used / total * 100) if total else 0
            return {"path": str(path), "total": total, "used": used, "free": free, "pct_used": pct, "error": None}
    except Exception:
        pass
    try:
        st = os.statvfs(path)
        total = st.f_blocks * st.f_frsize
        free  = st.f_bavail * st.f_frsize
        used  = total - st.f_bfree * st.f_frsize
        pct   = round(used / total * 100) if total else 0
        return {"path": str(path), "total": total, "used": used, "free": free, "pct_used": pct, "error": None}
    except Exception as exc:
        return {"path": str(path), "total": 0, "used": 0, "free": 0, "pct_used": 0, "error": str(exc)}


def _fmt_bytes(n: int) -> str:
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024:
            return f"{n:.1f} {unit}"
        n /= 1024
    return f"{n:.1f} PB"


# ---------------------------------------------------------------------------
# SSH host keys (Configuration → Hosts) — fs-trust-host.sh runs as fsbackup
# ---------------------------------------------------------------------------

_KNOWN_HOSTS  = Path("/var/lib/fsbackup/.ssh/known_hosts")
_HOSTNAME_RE  = re.compile(r"^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$")
_HOST_FP_RE   = re.compile(r"^SHA256:[A-Za-z0-9+/]{43}$")
_KH_PORT_RE   = re.compile(r"^\[[A-Za-z0-9][A-Za-z0-9.-]{0,252}\]:[0-9]{1,5}$")  # [host]:port
_KH_FOUND_RE  = re.compile(r"^# Host .* found: line ([0-9]+)")              # ssh-keygen -F


def _is_local_host(host: str) -> bool:
    """Mirror fs-runner.sh is_local_host: these targets rsync locally, no SSH."""
    import socket
    return host in ("localhost", socket.gethostname().split(".")[0], socket.getfqdn())


def _host_key_status(host: str) -> dict:
    """Trust state of a host in fsbackup's known_hosts (entries may be hashed,
    so look each host up with ssh-keygen -F rather than parsing the file).
    "lines" holds the known_hosts line numbers that matched."""
    if _is_local_host(host):
        return {"local": True, "trusted": False, "fingerprint": "", "lines": set()}
    try:
        found = subprocess.run(["ssh-keygen", "-F", host, "-f", str(_KNOWN_HOSTS)],
                               capture_output=True, text=True, timeout=5)
        keys = "\n".join(l for l in found.stdout.splitlines() if l and not l.startswith("#"))
        if found.returncode != 0 or not keys:
            return {"local": False, "trusted": False, "fingerprint": "", "lines": set()}
        lines = {int(m.group(1)) for l in found.stdout.splitlines() if (m := _KH_FOUND_RE.match(l))}
        fps = subprocess.run(["ssh-keygen", "-lf", "/dev/stdin"], input=keys + "\n",
                             capture_output=True, text=True, timeout=5).stdout.splitlines()
        # Prefer the ed25519 key (what fs-trust-host.sh seeds)
        fp = next((l.split()[1] for l in fps if "(ED25519)" in l),
                  fps[0].split()[1] if fps else "")
        return {"local": False, "trusted": True, "fingerprint": fp, "lines": lines}
    except Exception:
        return {"local": False, "trusted": False, "fingerprint": "", "lines": set()}


def _known_hosts_entries() -> list[tuple[int, list[str] | None]]:
    """(line number, host names) for each entry in fsbackup's known_hosts.
    Names is None for a hashed entry ("|1|…", written when ssh's HashKnownHosts
    is on), whose host can't be recovered. fs-trust-host.sh writes plain entries.
    Comments and marker lines (@cert-authority, @revoked) are skipped."""
    entries: list[tuple[int, list[str] | None]] = []
    try:
        with _KNOWN_HOSTS.open(errors="replace") as f:
            for n, line in enumerate(f, 1):
                field = line.split(None, 1)[0] if line.strip() else ""
                if not field or field.startswith(("#", "@")):
                    continue
                entries.append((n, None if field.startswith("|") else field.split(",")))
    except OSError:
        pass
    return entries


def _hosts_overview(target_hosts: list[str]) -> tuple[list[str], dict, int]:
    """For Configuration → Hosts (#137): the trusted hosts that aren't in
    targets.yml (trusted before their targets were added, or kept after they
    were removed), the key status of every listed host, and how many hashed
    entries match none of them (trusted, but the name can't be shown).
    An entry that names a targets.yml host, e.g. "host,192.0.2.10", is that host's."""
    entries = _known_hosts_entries()
    listed = set(target_hosts)
    others: list[str] = []
    for _, names in entries:
        if names is None or listed.intersection(names):
            continue
        name = next((n for n in names if _HOSTNAME_RE.match(n) or _KH_PORT_RE.match(n)), None)
        if name and name not in others and not _is_local_host(name):
            others.append(name)
    others.sort()
    host_keys = {h: _host_key_status(h) for h in target_hosts + others}
    matched = set().union(*(k["lines"] for k in host_keys.values()))
    unnamed = sum(1 for n, names in entries if names is None and n not in matched)
    return others, host_keys, unnamed


def _run_trust_script(*args: str) -> tuple[int, str]:
    script = SCRIPTS_DIR / "utils" / "fs-trust-host.sh"
    try:
        r = subprocess.run([str(script), *args], capture_output=True, text=True, timeout=30)
        return r.returncode, (r.stdout + r.stderr).strip()
    except subprocess.TimeoutExpired:
        return 1, "fs-trust-host.sh timed out"
    except Exception as e:
        return 1, str(e)


@app.post("/api/hosts/scan", response_class=HTMLResponse)
async def api_hosts_scan(request: Request, host: str = Form(...)):
    """Step 1: fetch the host's ed25519 key fingerprint for the operator to verify."""
    host = host.strip()
    ctx = {"request": request, "host": host, "step": "error", "message": "", "fingerprint": ""}
    if not _HOSTNAME_RE.match(host):
        ctx["message"] = "Invalid hostname — letters, digits, dots and dashes only."
    elif _is_local_host(host):
        ctx["message"] = f"{host} is this machine — local targets don't use SSH."
    else:
        rc, out = _run_trust_script("--scan", host)
        fp = next((l.split()[1] for l in out.splitlines() if l.startswith("FINGERPRINT ")), "")
        if rc != 0 or not _HOST_FP_RE.match(fp):
            ctx["message"] = out.splitlines()[-1] if out else "Scan failed"
        elif "already present" in out:
            ctx.update(step="present", fingerprint=fp,
                       stored=_host_key_status(host)["fingerprint"])
        else:
            ctx.update(step="confirm", fingerprint=fp)
    return templates.TemplateResponse("partials/host_trust.html", ctx)


@app.post("/api/hosts/trust", response_class=HTMLResponse)
async def api_hosts_trust(request: Request, host: str = Form(...), fingerprint: str = Form(...)):
    """Step 2: write the key — only if the host still presents the confirmed fingerprint."""
    host, fingerprint = host.strip(), fingerprint.strip()
    ctx = {"request": request, "host": host, "step": "error", "message": "", "fingerprint": fingerprint}
    if not _HOSTNAME_RE.match(host) or not _HOST_FP_RE.match(fingerprint):
        ctx["message"] = "Invalid hostname or fingerprint."
    else:
        rc, out = _run_trust_script("--expect", fingerprint, host)
        if rc == 0:
            ctx["step"] = "trusted"
            ctx["message"] = out.splitlines()[-1] if out else "Trusted"
        else:
            ctx["message"] = out.splitlines()[-1] if out else "Trust failed"
    return templates.TemplateResponse("partials/host_trust.html", ctx)


@app.get("/configuration", response_class=HTMLResponse)
async def configuration_page(request: Request, tab: str = "hosts", saved: str = ""):
    targets = load_targets()

    # Extract unique hosts from all classes
    hosts: list[str] = []
    seen: set[str] = set()
    for class_targets in targets.values():
        for t in class_targets:
            h = t.get("host", "")
            if h and h not in seen:
                seen.add(h)
                hosts.append(h)
    other_hosts: list[str] = []
    host_keys: dict = {}
    unnamed_keys = 0
    if tab == "hosts":
        other_hosts, host_keys, unnamed_keys = _hosts_overview(hosts)

    # Build per-target ZFS dataset size (used bytes, including snapshots).
    # One `zfs list` call for all datasets under SNAPSHOT_ROOT.
    zfs_base = str(SNAPSHOT_ROOT).lstrip("/")
    dataset_used: dict[str, int] = {}
    try:
        r = subprocess.run(
            ["zfs", "list", "-rHp", "-o", "name,used", zfs_base],
            capture_output=True, text=True, timeout=10,
        )
        for line in r.stdout.strip().splitlines():
            parts = line.split("\t")
            if len(parts) == 2:
                dataset_used[parts[0]] = int(parts[1])
    except Exception:
        pass

    target_volumes: dict[str, int | None] = {}
    for class_name, class_targets in targets.items():
        for t in class_targets:
            tid = t.get("id", "")
            key = f"{zfs_base}/{class_name}/{tid}"
            target_volumes[tid] = dataset_used.get(key)

    primary_disk = _disk_info(SNAPSHOT_ROOT)
    primary_disk["fmt_used"]  = _fmt_bytes(primary_disk["used"])
    primary_disk["fmt_free"]  = _fmt_bytes(primary_disk["free"])
    primary_disk["fmt_total"] = _fmt_bytes(primary_disk["total"])

    schedule = _load_schedule()
    s3_stats = _s3_bucket_stats() if tab == "volumes" else None

    return _template_response("configuration.html", {
        "request":        request,
        "tab":            tab,
        "saved":          saved == "1",
        "hosts":          hosts,
        "other_hosts":    other_hosts,
        "unnamed_keys":   unnamed_keys,
        "host_keys":      host_keys,
        "targets":        targets,
        "target_volumes": target_volumes,
        "run_classes":    CLASSES,
        "primary_disk":   primary_disk,
        "schedule":       schedule,
        "s3_stats":       s3_stats,
        "snapshot_root":  str(SNAPSHOT_ROOT),
        "s3_bucket":      S3_BUCKET,
    })


@app.get("/s3", response_class=HTMLResponse)
async def s3_page(request: Request, prefix: str = ""):
    """S3 bucket browser. prefix is a key prefix like 'weekly/class1/myapp/'."""
    objects  = []
    prefixes = []
    error    = None

    try:
        s3  = s3_client()
        paginator = s3.get_paginator("list_objects_v2")
        pages = paginator.paginate(
            Bucket=S3_BUCKET,
            Prefix=prefix,
            Delimiter="/",
        )
        for page in pages:
            for cp in page.get("CommonPrefixes") or []:
                prefixes.append(cp["Prefix"])
            for obj in page.get("Contents") or []:
                if obj["Key"] == prefix:
                    continue  # skip the prefix itself if it appears as an object
                objects.append({
                    "key":           obj["Key"],
                    "name":          obj["Key"].split("/")[-1],
                    "size":          obj["Size"],
                    "last_modified": obj["LastModified"],
                    "storage_class": obj.get("StorageClass", "STANDARD"),
                })
    except (BotoCoreError, ClientError) as e:
        error = str(e)

    # Build breadcrumb from prefix
    breadcrumbs = []
    parts = [p for p in prefix.rstrip("/").split("/") if p]
    for i, part in enumerate(parts):
        breadcrumbs.append({
            "name":   part,
            "prefix": "/".join(parts[:i+1]) + "/",
        })

    return templates.TemplateResponse("s3.html", {
        "request":     request,
        "prefix":      prefix,
        "prefixes":    prefixes,
        "objects":     objects,
        "breadcrumbs": breadcrumbs,
        "bucket":      S3_BUCKET,
        "error":       error,
    })


@app.get("/api/s3/download")
async def s3_download(key: str):
    """Generate a presigned URL for the given S3 key and redirect to it."""
    try:
        s3  = s3_client()
        url = s3.generate_presigned_url(
            "get_object",
            Params={"Bucket": S3_BUCKET, "Key": key},
            ExpiresIn=PRESIGN_TTL,
        )
        return RedirectResponse(url)
    except (BotoCoreError, ClientError) as e:
        return HTMLResponse(f"<p class='text-red-400 text-sm'>Error: {e}</p>", status_code=500)


# ---------------------------------------------------------------------------
# HTMX API endpoints
# ---------------------------------------------------------------------------

@app.get("/api/snapshots", response_class=HTMLResponse)
async def api_snapshots(
    request: Request,
    tier: str = "",
    cls: str = "",
    target: str = "",
    snap_date: str = "",
    orphan_only: str = "",
):
    """Return just the snapshot table rows for HTMX filter updates."""
    show_orphan_only = orphan_only == "1"
    snaps = list_snapshots(
        tier_filter=tier or None,
        class_filter=cls or None,
        target_filter=target or None,
        date_filter=snap_date or None,
        orphan_only=show_orphan_only,
    )
    return templates.TemplateResponse("partials/snapshot_rows.html", {
        "request":     request,
        "snapshots":   snaps,
        "orphan_only": show_orphan_only,
    })


@app.get("/api/tier-dates", response_class=HTMLResponse)
async def api_tier_dates(request: Request, tier: str = "daily"):
    """Return a datalist of available dates for a given tier (for the date picker)."""
    dates = sorted(
        {s["date"] for s in list_snapshots(tier_filter=tier or None)},
        reverse=True,
    )
    options = "".join(f'<option value="{d}"></option>' for d in dates)
    return HTMLResponse(f'<datalist id="tier-dates">{options}</datalist>')


@app.get("/api/browse", response_class=HTMLResponse)
async def api_browse(request: Request, path: str = ""):
    """Return directory listing partial for HTMX tree expansion."""
    entries = []
    error   = None

    if path:
        # Resolve before the containment check so ../ cannot escape the root.
        browse_path = Path(path).resolve()
        if not browse_path.is_relative_to(SNAPSHOT_ROOT):
            error = "Path is outside snapshot root."
            browse_path = None

        if browse_path and browse_path.is_dir():
            for entry in sorted(browse_path.iterdir(), key=lambda e: (e.is_file(), e.name)):
                stat = entry.stat(follow_symlinks=False)
                entries.append({
                    "name":   entry.name,
                    "path":   str(entry),
                    "is_dir": entry.is_dir(),
                    "size":   stat.st_size if entry.is_file() else None,
                    "mtime":  datetime.fromtimestamp(stat.st_mtime).strftime("%Y-%m-%d %H:%M"),
                })

    return templates.TemplateResponse("partials/dir_entries.html", {
        "request": request,
        "entries": entries,
        "error":   error,
    })


# Map unit name prefixes/patterns to their log files in _LOG_DIR (#113).
# Per-class units: fsbackup-runner-{type}@{class}.service → backup-{class}.log,
# fsbackup-doctor@{class}.service → doctor-{class}.log (the doctor also prints its
# report to the journal). fs-orphans.log records orphan events for all classes and
# is exposed under the pseudo-unit "fs-orphans".
_UNIT_LOG_MAP = [
    ("fsbackup-s3-export",   _LOG_DIR / "s3-export.log"),
    ("fsbackup-retention",   _LOG_DIR / "retention.log"),
    ("fs-orphans",           _LOG_DIR / "fs-orphans.log"),
    ("fsbackup-scrub",       _LOG_DIR / "scrub.log"),
]

def _unit_log_file(unit: str) -> Path | None:
    # Per-class logs: fsbackup-runner-{daily|weekly|monthly}@class{N}.service
    # and fsbackup-doctor@class{N}.service
    for prefix, stem in (("fsbackup-runner-", "backup"), ("fsbackup-doctor@", "doctor")):
        if unit.startswith(prefix):
            for cls in CLASSES:
                if f"@{cls}" in unit:
                    return _LOG_DIR / f"{stem}-{cls}.log"
    for prefix, path in _UNIT_LOG_MAP:
        if unit.startswith(prefix):
            return path
    return None


def _is_regular_file(path: Path) -> bool:
    """path itself is a regular file: not a symlink, FIFO, directory, ..."""
    try:
        return stat.S_ISREG(path.lstat().st_mode)
    except OSError:
        return False


def _rotated_logs(log_path: Path) -> list[Path]:
    """Uncompressed rotated copies of log_path (<name>.log-YYYYMMDD), oldest
    first. Regular files only, as in the History tab."""
    return sorted(p for p in log_path.parent.glob(
        f"{log_path.name}-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]"
    ) if _is_regular_file(p))


def _journal_file_lines(path: Path) -> list[str]:
    """All lines of a plain log file, read through _history_open (no symlinks
    followed, never blocks on a FIFO, regular files only)."""
    with _history_open(path, False) as f:
        return f.read().splitlines()


@app.get("/api/journal/{unit:path}", response_class=HTMLResponse)
async def api_journal(request: Request, unit: str, n: int = 200):
    """Return the last n lines of the unit's log file in _LOG_DIR, falling back
    to journalctl for units with no log file (yet). Like the History tab, only
    regular files are read: a symlink or FIFO in LOG_DIR counts as no file."""
    lines: list[str] = []
    error: str = ""

    log_path = _unit_log_file(unit)
    use_journal = log_path is None
    if log_path:
        rotated = _rotated_logs(log_path)
        try:
            current = stat.S_ISREG(log_path.lstat().st_mode)
        except FileNotFoundError:
            current = False
        except OSError:
            current = True   # e.g. permission denied: let the read below report it
        if current or rotated:
            try:
                combined: list[str] = []
                # Include the most recent uncompressed rotated file (delaycompress),
                # giving ~1-2 nights of history in the viewer.
                if rotated:
                    combined += _journal_file_lines(rotated[-1])
                if current:
                    combined += _journal_file_lines(log_path)
                lines = combined[-n:]
            except Exception as e:
                error = str(e)
        else:
            # No file yet (e.g. a doctor or scrub that hasn't run since #113):
            # real units fall back to the journal; the "fs-orphans" pseudo-unit
            # has no journal and just shows as empty.
            use_journal = unit.startswith("fsbackup-")

    if use_journal:
        try:
            r = subprocess.run(
                ["journalctl", "-u", unit, "-n", str(n), "--no-pager",
                 "--output=short-iso", "--no-hostname"],
                capture_output=True, text=True, timeout=8
            )
            lines = r.stdout.splitlines() if r.returncode == 0 else []
            error = r.stderr.strip() if r.returncode != 0 else ""
        except Exception as e:
            error = str(e)

    return templates.TemplateResponse("partials/journal.html", {
        "request": request,
        "unit":    unit,
        "lines":   lines,
        "error":   error,
    })


# ---------------------------------------------------------------------------
# Logs > History tab (#115): browse rotated log files in _LOG_DIR by date
# ---------------------------------------------------------------------------
#
# logrotate (conf/logrotate.fsbackup) rotates every *.log daily with dateext and
# delaycompress, keeping 30: <base>.log (current), <base>.log-YYYYMMDD (newest
# rotated copy, plain) and older <base>.log-YYYYMMDD.gz. A file is dated the day
# it was rotated (just after midnight), so it mostly holds the previous day's
# runs; the file list also shows each file's first timestamp for that reason.
#
# Path safety: a request only ever carries a source key (allow-listed in
# _HISTORY_SOURCES) and a day (YYYYMMDD or "current"). Filenames come from
# scanning _LOG_DIR and matching _HISTORY_FILE_RE; nothing from the request is
# joined into a path. Files are opened with O_NOFOLLOW, and .gz files are
# decompressed in memory while streaming (gzip), never extracted to disk.

_HISTORY_GROUP_ORDER = ("Backup", "Doctor", "Maintenance")


def _build_history_sources() -> dict[str, dict[str, str]]:
    """source key (= log basename in _LOG_DIR, per #113) -> group + labels."""
    sources: dict[str, dict[str, str]] = {}
    for cls in CLASSES:
        sources[f"backup-{cls}"] = {"group": "Backup", "short": cls, "label": f"Backup — {cls}"}
    for cls in CLASSES:
        sources[f"doctor-{cls}"] = {"group": "Doctor", "short": cls, "label": f"Doctor — {cls}"}
    sources["fs-orphans"] = {"group": "Doctor",      "short": "Orphans",   "label": "Orphans"}
    sources["retention"]  = {"group": "Maintenance", "short": "Retention", "label": "Retention"}
    sources["s3-export"]  = {"group": "Maintenance", "short": "S3 export", "label": "S3 export"}
    sources["scrub"]      = {"group": "Maintenance", "short": "ZFS scrub", "label": "ZFS scrub"}
    return sources


_HISTORY_SOURCES = _build_history_sources()

# <base>.log | <base>.log-YYYYMMDD | <base>.log-YYYYMMDD.gz (used with fullmatch)
_HISTORY_FILE_RE = re.compile(r"(?P<base>[A-Za-z0-9_-]+)\.log(?:-(?P<day>[0-9]{8})(?P<gz>\.gz)?)?")
# Leading "date -Is" timestamp of a log line (also matches the old s3-export format)
_HISTORY_TS_RE = re.compile(r"([0-9]{4})-([0-9]{2})-([0-9]{2})[T ]([0-9]{2}:[0-9]{2})")
_HISTORY_TAIL_LINES = 5000       # lines rendered by default: the end of the file
_HISTORY_MAX_LINES  = 100_000    # hard cap for "show all"; bigger files: download
# O_NOFOLLOW: never read through a symlink. O_NONBLOCK: opening a FIFO for
# reading would otherwise block until a writer shows up (it does nothing for a
# regular file). _log_fd_open then refuses anything that isn't a regular file.
_HISTORY_OPEN_FLAGS = (os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
                       | getattr(os, "O_NONBLOCK", 0))


def _valid_history_day(day: str) -> bool:
    """'current', or a real calendar date as YYYYMMDD. fullmatch on [0-9] so
    neither non-ASCII digits nor a trailing newline (which ^...$ allows) pass."""
    if day == "current":
        return True
    if not re.fullmatch(r"[0-9]{8}", day or ""):
        return False
    try:
        datetime.strptime(day, "%Y%m%d")
    except ValueError:
        return False
    return True


def _history_size(n: int) -> str:
    if n < 1024:
        return f"{n} B"
    size = float(n)
    for unit in ("KB", "MB", "GB"):
        size /= 1024
        if size < 1024 or unit == "GB":
            break
    return f"{size:.1f} {unit}"


def _history_scan() -> tuple[dict[str, list[dict]], str]:
    """One pass over _LOG_DIR. Returns ({source: [file, ...]}, dir_error): each
    source's files newest first ("current", then by date descending), and
    dir_error "" | "missing" (no LOG_DIR yet) | "unreadable". Only regular
    files are listed (never symlinks); other names in the dir are ignored."""
    by_source: dict[str, dict[str, dict]] = {key: {} for key in _HISTORY_SOURCES}
    dir_error = ""
    try:
        with os.scandir(_LOG_DIR) as it:
            for entry in it:
                m = _HISTORY_FILE_RE.fullmatch(entry.name)
                if not m or m["base"] not in by_source:
                    continue
                day = m["day"] or "current"
                if not _valid_history_day(day):
                    continue
                try:
                    if not entry.is_file(follow_symlinks=False):
                        continue
                    st = entry.stat(follow_symlinks=False)
                except OSError:
                    continue
                files = by_source[m["base"]]
                prev = files.get(day)
                # <name>-D and <name>-D.gz only coexist while logrotate is still
                # writing the .gz: the plain file is the complete one.
                if prev is not None and not prev["compressed"]:
                    continue
                files[day] = {
                    "day":        day,
                    "name":       entry.name,
                    "compressed": bool(m["gz"]),
                    "size":       st.st_size,
                    "size_h":     _history_size(st.st_size),
                    "mtime":      datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d %H:%M"),
                    "date_label": "current" if day == "current" else f"{day[:4]}-{day[4:6]}-{day[6:]}",
                    "weekday":    "" if day == "current" else datetime.strptime(day, "%Y%m%d").strftime("%a"),
                }
    except FileNotFoundError:
        dir_error = "missing"
    except OSError:
        dir_error = "unreadable"
    return {
        key: sorted(files.values(),
                    key=lambda f: "99999999" if f["day"] == "current" else f["day"],
                    reverse=True)
        for key, files in by_source.items()
    }, dir_error


def _history_path(name: str) -> Path | None:
    """Path of a scanned log file, re-checked: a known log filename whose resolved
    path sits directly in _LOG_DIR (a symlink pointing elsewhere is refused)."""
    if not _HISTORY_FILE_RE.fullmatch(name):
        return None
    base = _LOG_DIR.resolve()
    path = base / name
    if path.resolve().parent != base:
        return None
    return path


def _log_fd_open(path: Path):
    """Binary file object for a log file in _LOG_DIR, opened with
    _HISTORY_OPEN_FLAGS. Raises OSError for a symlink (ELOOP), and for anything
    that turns out not to be a regular file, e.g. a FIFO swapped in after the
    directory scan."""
    fd = os.open(path, _HISTORY_OPEN_FLAGS)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError(errno.EINVAL, "not a regular file")
        return os.fdopen(fd, "rb")
    except BaseException:
        os.close(fd)
        raise


@contextmanager
def _history_open(path: Path, compressed: bool):
    """Text reader over a log file (UTF-8, bad bytes replaced; lines split on \\n
    only). A .gz file is decompressed on the fly in memory, nothing on disk."""
    raw = _log_fd_open(path)
    with raw:
        if compressed:
            with gzip.GzipFile(fileobj=raw) as gz, \
                 io.TextIOWrapper(gz, encoding="utf-8", errors="replace", newline="\n") as f:
                yield f
        else:
            with io.TextIOWrapper(raw, encoding="utf-8", errors="replace", newline="\n") as f:
                yield f


def _history_first_ts(path: Path, compressed: bool) -> str:
    """'YYYY-MM-DD HH:MM' of the first timestamped line near the top, or ''."""
    try:
        with _history_open(path, compressed) as f:
            for _ in range(5):
                line = f.readline(1024)
                if not line:
                    break
                m = _HISTORY_TS_RE.match(line)
                if m:
                    return f"{m[1]}-{m[2]}-{m[3]} {m[4]}"
    except (OSError, EOFError, zlib.error):
        pass
    return ""


def _history_tail(path: Path, compressed: bool, limit: int) -> tuple[list[str], int, str]:
    """Stream the file line by line, keeping only the last `limit` lines (memory
    stays bounded by `limit`). Returns (lines, total_lines, warning). A damaged
    or truncated .gz yields the lines read so far plus a warning; other I/O
    errors (e.g. permission denied) propagate."""
    tail: deque[str] = deque(maxlen=limit)
    total = 0
    warning = ""
    try:
        with _history_open(path, compressed) as f:
            for line in f:
                tail.append(line.rstrip("\r\n"))
                total += 1
    except (gzip.BadGzipFile, EOFError, zlib.error):
        warning = "The compressed file is damaged or incomplete; showing only the lines that could be read."
    return list(tail), total, warning


class _HistoryError(Exception):
    """A rejected history request: HTTP status + a message safe to show (no paths)."""
    def __init__(self, status: int, message: str):
        super().__init__(message)
        self.status = status
        self.message = message


def _history_find(source: str, day: str) -> tuple[dict, list[dict], int, Path]:
    """Validate (source, day) and look the file up in a fresh scan of _LOG_DIR.
    Returns (file, source's files newest first, index, path) or raises
    _HistoryError: 404 unknown source, 400 malformed date, 500 unreadable
    LOG_DIR, 404 no such file."""
    if source not in _HISTORY_SOURCES:
        raise _HistoryError(404, "Unknown log source.")
    if not _valid_history_day(day):
        raise _HistoryError(400, "Invalid date: expected YYYYMMDD or 'current'.")
    found, dir_error = _history_scan()
    if dir_error == "unreadable":
        raise _HistoryError(500, "The log directory can't be read by the web service.")
    files = found[source]
    for i, f in enumerate(files):
        if f["day"] == day:
            path = _history_path(f["name"])
            if path is not None:
                return f, files, i, path
            break
    raise _HistoryError(404, "Log file not found.")


@app.get("/api/logs/history/{source}", response_class=HTMLResponse)
def api_logs_history_files(request: Request, source: str):
    """HTMX partial: the source's log files, newest first, with size, gz flag and
    first timestamp. A source with no files renders an empty state (200)."""
    meta = _HISTORY_SOURCES.get(source)
    if meta is None:
        return _template_response("partials/log_history_files.html", {
            "request": request, "error": "Unknown log source.",
        }, status_code=404)
    found, dir_error = _history_scan()
    files = found[source]
    for f in files:
        path = _history_path(f["name"])
        f["first_ts"] = _history_first_ts(path, f["compressed"]) if path else ""
    return _template_response("partials/log_history_files.html", {
        "request":   request,
        "source":    source,
        "meta":      meta,
        "basename":  f"{source}.log",
        "files":     files,
        "total_h":   _history_size(sum(f["size"] for f in files)),
        "dir_error": dir_error,
        "error":     "",
    })


@app.get("/api/logs/history/{source}/{day}", response_class=HTMLResponse)
def api_logs_history_view(request: Request, source: str, day: str,
                          show_all: str = Query("", alias="all")):
    """HTMX partial: one log file in the log viewer. Renders the last
    _HISTORY_TAIL_LINES lines, or with ?all=1 up to _HISTORY_MAX_LINES."""
    meta = _HISTORY_SOURCES.get(source)
    ctx = {"request": request, "source": source if meta else "", "day": "",
           "meta": meta, "error": ""}
    gone = "No log file for that date; it may have been rotated out. Reload the file list."
    try:
        f, files, idx, path = _history_find(source, day)
    except _HistoryError as e:
        ctx["error"] = gone if (e.status == 404 and meta) else e.message
        return _template_response("partials/log_history_view.html", ctx, status_code=e.status)

    want_all = show_all == "1"
    try:
        lines, total, warning = _history_tail(
            path, f["compressed"], _HISTORY_MAX_LINES if want_all else _HISTORY_TAIL_LINES)
    except FileNotFoundError:
        ctx["error"] = gone
        return _template_response("partials/log_history_view.html", ctx, status_code=404)
    except OSError:
        ctx["error"] = "Could not read this log file. Check that the web service's user can read LOG_DIR."
        return _template_response("partials/log_history_view.html", ctx, status_code=500)

    ctx.update({
        "day":        f["day"],
        "file":       f,
        "lines":      lines,
        "total":      total,
        "total_h":    f"{total:,}",
        "shown_h":    f"{len(lines):,}",
        "tail_limit": _HISTORY_TAIL_LINES,
        "tail_h":     f"{_HISTORY_TAIL_LINES:,}",
        "truncated":  total > len(lines),
        "show_all":   want_all,
        "warning":    warning,
        "newer":      files[idx - 1] if idx > 0 else None,
        "older":      files[idx + 1] if idx + 1 < len(files) else None,
    })
    return _template_response("partials/log_history_view.html", ctx)


@app.get("/api/logs/history/{source}/{day}/download")
def api_logs_history_download(source: str, day: str):
    """The raw file exactly as stored. A .gz is sent compressed as
    application/gzip under its .gz name, with no Content-Encoding (so the browser
    saves it as-is instead of silently inflating it); plain files go out as
    text/plain. Reads stop at the size seen when the file was opened, so a job
    appending to the current file mid-download can't corrupt the response."""
    try:
        f, _, _, path = _history_find(source, day)
    except _HistoryError as e:
        return PlainTextResponse(e.message, status_code=e.status)
    try:
        fh = _log_fd_open(path)
        size = os.fstat(fh.fileno()).st_size
    except FileNotFoundError:
        return PlainTextResponse("Log file not found.", status_code=404)
    except OSError:
        return PlainTextResponse("Could not read log file.", status_code=500)

    def chunks():
        with fh:
            left = size
            while left > 0:
                buf = fh.read(min(65536, left))
                if not buf:
                    break
                left -= len(buf)
                yield buf

    headers = {
        "Content-Disposition":    f'attachment; filename="{f["name"]}"',
        "X-Content-Type-Options": "nosniff",
        "Cache-Control":          "no-store",
    }
    # Rotated files never change, so their length is known. The current file can
    # be truncated by logrotate (copytruncate) mid-download: send it chunked.
    if f["day"] != "current":
        headers["Content-Length"] = str(size)
    media = "application/gzip" if f["compressed"] else "text/plain; charset=utf-8"
    return StreamingResponse(chunks(), media_type=media, headers=headers)


@app.post("/api/run/rename-target", response_class=HTMLResponse)
async def api_rename_target(
    request: Request,
    cls:      str = Form(...),
    from_id:  str = Form(...),
    to_id:    str = Form(default=""),
    mode:     str = Form(...),       # "move" or "delete"
    dry_run:  str = Form(default=""), # "1" if checked
):
    """Run fs-target-rename.sh (via sudo) and return its output.

    Runs synchronously — zfs rename/destroy return quickly — so the result
    (including a dry-run preview or a failure) is shown in the modal."""
    result_msg = ""
    result_ok  = False
    output     = ""

    from_id = from_id.strip()
    to_id   = to_id.strip()
    is_dry  = dry_run == "1"

    if mode not in ("move", "delete"):
        result_msg = "Invalid mode — must be move or delete"
    elif cls not in CLASSES:
        result_msg = "Invalid class"
    elif not _valid_target_id(from_id):
        result_msg = "Invalid 'from' target ID"
    elif mode == "move" and not _valid_target_id(to_id):
        result_msg = "Invalid 'to' target ID"
    elif mode == "move" and to_id == from_id:
        result_msg = "New ID is the same as the current ID"
    else:
        script = SCRIPTS_DIR / "utils" / "fs-target-rename.sh"
        cmd = ["sudo", "-n", str(script), "--class", cls, "--from", from_id, f"--{mode}"]
        if mode == "move":
            cmd += ["--to", to_id]
        if is_dry:
            cmd.append("--dry-run")
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
            output = (r.stdout + r.stderr).strip()
            if r.returncode == 0:
                result_ok = True
                if is_dry:
                    result_msg = "Dry run — no changes made. Uncheck \"Dry run\" to apply."
                elif mode == "move":
                    result_msg = (f"Moved {from_id} → {to_id}. Now change the id in targets.yml to "
                                  f"{to_id}, or the next run will re-create an empty {from_id}.")
                else:
                    result_msg = f"Wiped history for {from_id}. The next run starts it fresh."
            elif _sudo_refused(output):
                result_msg = "sudo not permitted — add the fsbackup-target-rename sudoers drop-in (see fs-install.sh)"
            else:
                result_msg = f"fs-target-rename.sh failed (exit {r.returncode})"
        except subprocess.TimeoutExpired:
            result_msg = "fs-target-rename.sh timed out after 300s"
        except Exception as e:
            result_msg = str(e)

    return templates.TemplateResponse("partials/run_result.html", {
        "request":    request,
        "result_ok":  result_ok,
        "result_msg": result_msg,
        "output":     output,
    })


def _target_backup_state(cls: str, target: str) -> tuple[str, str]:
    """(state, message) of a single-target backup, for its inline view on
    Configuration → Targets. state: running | done | failed | busy | moved,
    where moved means the class's slot now holds another target's run."""
    job = _jobs.get(f"target-{cls}") if cls in CLASSES else None
    if not job or job.get("target") != target:
        return "moved", ""
    if job["status"] == "failed" and job["rc"] == _RUNNER_BUSY_RC:
        return "busy", f"Busy: another {cls} run is in progress. Try again later."
    return job["status"], ""


@app.post("/api/run/target", response_class=HTMLResponse)
async def api_run_target(
    request: Request,
    cls:    str = Form(default=""),
    target: str = Form(default=""),
    view:   str = Form(default=""),   # "inline": Configuration → Targets row
):
    """Back up one target: fs-runner.sh <class's type> --class <cls> --target <id>
    (#139). One single-target slot per class (job key target-<cls>), so it
    doesn't replace the class runner's status and tail. The runner's per-class
    lock refuses it (exit 75) while a timer or CLI run of the class is active."""
    key = f"target-{cls}"
    result_ok  = False
    result_msg = ""

    if cls not in CLASSES:
        result_msg = "Unknown class"
    elif not _valid_target_id(target) or target not in _class_target_ids(cls):
        result_msg = f"{target or 'No target'} is not a target of {cls} in targets.yml"
    elif _job_running(key):
        result_msg = f"A single-target backup of {cls} ({_jobs[key].get('target', '')}) is already running"
    elif _job_running(f"runner-{cls}"):
        result_msg = f"The {cls} runner is running; try again when it has finished"
    else:
        cmd = _JOB_COMMANDS[f"runner-{cls}"][:2] + ["--class", cls, "--target", target]
        try:
            _start_job(key, cmd, target=target)
            result_ok  = True
            result_msg = f"Started {target}"
        except Exception as e:
            result_msg = str(e)

    if view == "inline":
        return templates.TemplateResponse("partials/target_backup.html", {
            "request": request,
            "cls":     cls,
            "target":  target,
            "state":   "running" if result_ok else "error",
            "message": result_msg,
        })
    return templates.TemplateResponse("partials/run_result.html", {
        "request":    request,
        "result_ok":  result_ok,
        "result_msg": result_msg,
        "unit":       key,
    })


@app.get("/api/run/target/status", response_class=HTMLResponse)
async def api_run_target_status(request: Request, cls: str = "", target: str = ""):
    """Inline state of a single-target backup (polled by its Targets row)."""
    state, message = _target_backup_state(cls, target)
    return templates.TemplateResponse("partials/target_backup.html", {
        "request": request,
        "cls":     cls,
        "target":  target,
        "state":   state,
        "message": message,
    })


@app.post("/api/run/{action}", response_class=HTMLResponse)
async def api_run(request: Request, action: str, cls: str = Form(default="")):
    """
    Trigger a job. action: runner | doctor (with cls), or a class-less system
    job: retention-dryrun | retention | s3-export
    Spawns the script directly as a subprocess; output streamed into an
    in-memory deque visible via the status poller. No systemd dependency.
    """
    key = f"{action}-{cls}" if cls else action
    cmd = _JOB_COMMANDS.get(key)
    result_msg = ""
    result_ok  = False

    if not cmd:
        result_msg = f"Unknown job: {key}"
    elif _job_running(key):
        result_msg = f"{key} is already running"
    else:
        try:
            _start_job(key, cmd)
            result_ok  = True
            result_msg = f"Started {key}"
        except Exception as e:
            result_msg = str(e)

    return templates.TemplateResponse("partials/run_result.html", {
        "request":    request,
        "result_ok":  result_ok,
        "result_msg": result_msg,
        "unit":       key,
    })


if __name__ == "__main__":
    import uvicorn
    kwargs = dict(
        host=os.environ.get("HOST", "0.0.0.0"),
        port=int(os.environ.get("PORT", "8080")),
        reload=False,
    )
    # Behind a reverse proxy, trust X-Forwarded-* only from the proxy so
    # request.client.host / scheme reflect the real client (used by the login
    # throttle). Without this, every request appears to come from the proxy.
    if PROXY_TRUSTED_IPS:
        kwargs["proxy_headers"] = True
        kwargs["forwarded_allow_ips"] = PROXY_TRUSTED_IPS
    uvicorn.run("main:app", **kwargs)
