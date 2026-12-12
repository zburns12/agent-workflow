#!/usr/bin/env bash
#
# fleet-task.sh — the shared task ledger (LYS-789, Phase C design LYS-753).
# One record per dispatched task, plain files on THIS Mac, written only by kit
# scripts (this one, and bin/launch-worker.sh through it). Claude Code and Pi
# orchestrators use the same commands, so either can pick a task up from disk.
#
#   fleet-task.sh list                              open tasks, one per line
#   fleet-task.sh show <task>                       the record, its lock state
#   fleet-task.sh phase <task> <new-phase>          owner only, table below
#   fleet-task.sh own <task>                        take an UNOWNED task
#   fleet-task.sh release <task>                    owner only; leaves it unowned
#   fleet-task.sh takeover <task> [--zach-override] change an OWNED task's owner
#   fleet-task.sh delivery <task> <value>           owner only, table below
#   fleet-task.sh evidence <task> <kind> <ref...>   owner only, kinds below
#   fleet-task.sh unlock <task>                     clear a lock whose holder is gone
# Kit-internal (bin/launch-worker.sh):
#   fleet-task.sh claim --client C --slug S --issue I --class X --tier T
#       --harness H --provider P --model M --branch B
#       [--approval-event E --approval-by A --approval-time T --approval-scope H]
#       [--check | --dry-run]
#   fleet-task.sh launched <task> --handle H --worktree W --branch B --base SHA|- [--note N]
#   fleet-task.sh launch-uncertain <task> --reason R [--handle H] [--worktree W] [--branch B]
#                                  ANY failed spawn: record what was reported
#                                  (or nothing), keep it dispatched
# Kit-internal (bin/fleet-ctl.sh retry, LYS-794):
#   fleet-task.sh retried --handle H --reason TOKEN
#                                  count one bounded retry of the open task
#                                  whose handle is H (see Retry counter)
# Every command also takes --owner <id> (see Owner). A task is named
# {client}/{slug}: client [A-Za-z0-9][A-Za-z0-9_-]{0,63}, slug
# [A-Za-z0-9][A-Za-z0-9_-]{0,127}.
#
# Exit codes: 0 ok; 1 an I/O failure; 2 usage, or a damaged / unsafe ledger
# file (one `error: task ledger:` line naming the file, nothing rewritten);
# 4 refused (one `REFUSED:` line naming the reason and, for ownership, the
# owner; nothing changed).
#
# NO WORKER STATE. working / blocked / done / dead are never stored: read them
# from the backend with `bin/fleet-ctl.sh state <handle>` when needed. The
# ledger holds only orchestration facts.
#
# Files, under ${FLEET_TASK_DIR:-$HOME/.local/state/fleet-tasks} (directory
# 0700, files 0600; a directory or file with wider permissions, a symlink, or
# one owned by someone else is refused, as drivers/rex.sh refuses its launch
# records):
#   {client}/                    one directory per client, 0700
#   {client}/{slug}.task         the record
#   {client}/{slug}.events       the append-only event log
#   {client}/{slug}.lock         the per-task lock (pid=, start=, task=)
#   {client}/{slug}.{created}.archived
#                                a closed / abandoned record moved aside by
#                                the next claim of the same task
#   .claims.lock                 held while a claim scans and creates
#   .gate                        the flock(2) gate for lock creation and unlock
#   .{slug}.*                    temporary files (ignored by every reader)
#
# Record: `key=value` lines, written in this order, every value validated on
# write AND on read (a record that fails is refused by every command):
#   client slug issue class tier harness provider model handle worktree branch
#   base phase delivery owner created updated pr approval, then retry= when
#   set, then zero or more evidence= lines. `-` means "not set"; no value is empty. Values are
#   printable ASCII; only worktree may hold a space; approval and evidence are
#   space-separated fields with an exact count per kind. A NUL, a CR, a control
#   or non-ASCII byte, an unknown or repeated key, an empty value or field, an
#   extra field, an unknown phase / delivery / class, or a missing final
#   newline makes the record damaged.
#
# Phases and the ONLY allowed transitions (`phase`):
#   dispatched -> verifying | abandoned
#   verifying  -> follow-up | in-review | abandoned
#   follow-up  -> verifying | abandoned
#   in-review  -> follow-up | merged | abandoned
#   merged     -> closed   (only when delivery is not-required or delivered)
#   closed, abandoned: terminal — no command changes them; the next claim of
#   the same task moves the record aside and starts a new one.
# Nothing sets abandoned automatically once a driver was invoked (FOLLOWUP-2
# #1, fail safe: a spawn can fail AFTER a worker started, even with nothing
# on stdout). After ANY failed spawn or contract violation the launcher runs
# `launch-uncertain`: the reported handle / worktree / branch, if any, are
# recorded (`-` and "reported nothing" in the event otherwise), the record
# stays OPEN in dispatched, so the conflict check keeps refusing new launches
# of that issue and task, and the owner resolves it by hand — check what
# exists, kill and close out anything found, then `phase <task> abandoned`.
#
# Delivery is a separate field (engineering merge is never client delivery):
# data class internal starts not-required, any other class starts pending.
#   not-required -> pending
#   pending      -> approved
#   approved     -> delivered | pending
#   delivered: final.
#
# Owner: the orchestrator session — the Rex block id in REX_BLOCK when set,
# else an explicit --owner <id> (both given and different: refused). Every
# state-changing command checks that the caller is the owner and refuses
# otherwise, naming the owner. `own` takes an unowned task; `takeover` is the
# ONLY way to change the owner of an owned task, and it is never automatic: it
# is allowed only when the recorded owner is a Rex block that no longer exists
# (asked read-only: `rex --autostart=false [-S FLEET_REX_SERVER] block ls -s
# <owner> --json` exits 3 "not found"), or with --zach-override. A live block,
# an owner that is not a Rex block id, no rex CLI, or any other rex answer
# means liveness is unknown, and takeover refuses. Every takeover is an event
# naming the previous owner and the reason.
#
# Event log, one tab-separated line per change, append only:
#   time  actor-kind  actor-harness  caller-id  command  old  new  detail
# actor-kind is FLEET_ACTOR_KIND (human | engineering-agent | business-agent;
# REQUIRED — a command without it is refused), actor-harness is
# FLEET_ACTOR_HARNESS (claude | pi | -; unset = -). Both are DECLARED by the
# caller: the ledger records them and does not prove them (the agent
# identities of LYS-796 act on Linear and GitHub, not on this ledger). Control characters in any field are
# replaced by `?`, an empty field is `-`. The record is renamed into place
# first, then its event line is appended.
#
# Retry counter (LYS-794): retry=<count> <time of the last retry>, optional —
# absent (a record written before LYS-794, or one never retried) reads as
# "-", no retries, and is written only once set. Only `retried` changes it,
# for bin/fleet-ctl.sh retry, BEFORE the driver sends its fixed turn (a crash
# or a failed send leaves the retry counted). `retried` finds the ONE open
# record whose handle is H (none, or more than one: refused), takes its lock,
# and refuses — exit 4, one REFUSED: line, nothing changed — when the caller
# is not the owner, the task is closed / abandoned, the task already has
# FLEET_RETRY_MAX_PER_TASK (2) retries, or fewer than
# ${FLEET_RETRY_MIN_WAIT:-60} seconds have passed since its last retry. TOKEN
# is the driver's matched pattern token ([a-z0-9-], never worker text); the
# event line is `retry <old> -> <new>` with detail `reason <token>; handle <H>`.
#
# Evidence: references to RE-CHECK, never approvals. Nothing in the ledger is
# an approval, and no command turns a reference into one.
#   evidence <task> pr <https-url>                         sets pr=
#   evidence <task> merge <commit> <merged-by> <time>      adds an evidence= line
#   evidence <task> delivery <linear-comment-or-event-id> <author>
#                                                          adds an evidence= line
#   evidence <task> execution-approval <linear-event-id> <approver> <time> <scope-hash>
#                                                          sets approval=
# Times are UTC, YYYY-MM-DDTHH:MM:SSZ. The launcher's four --approval-* values
# fill approval= at claim; without them it prints one line saying no reference
# is recorded and refuses nothing on that ground (only the gated intake
# script, LYS-791, can check one against Linear).
#
# Atomic and crash-safe: a claim writes a temporary file and hard-links it to
# {slug}.task (exclusive: fails if the record exists), under .claims.lock, so
# two claims for one task — or two tasks for one issue — cannot both succeed.
# Every update holds {slug}.lock, writes a temporary file in the same
# directory, fsyncs it and renames it over the record. A process killed at any
# point leaves the old record or the new one, never a partial one. A lock is a
# hard-linked file naming its holder's pid and start time; a leftover lock
# (holder gone, or a different process now on that pid) is REPORTED with the
# task name and never broken silently. `fleet-task.sh unlock <task>` clears
# the task's lock — and a claim lock left by a claim of that task — only when
# the holder is provably gone; otherwise it refuses. FLEET_TASK_LOCK_WAIT
# (seconds, default 5) is how long a command waits for a LIVE holder.
# The gate (FOLLOWUP-1 #2): every lock CREATION (the hard link) and the whole
# of `unlock` (inspect, compare, unlink) run under an exclusive flock(2) on
# ${FLEET_TASK_DIR}/.gate. So identifying a lock as stale and removing it is
# one step: no other unlock can remove it and no writer can create a new lock
# in between, and an unlock can never delete a live holder's lock. The gate is
# a kernel lock, released when its process exits however it exits, so it can
# never be left over; it is held only for an instant by writers.
# Archives (FOLLOWUP-1 #3): {slug}.{created}.archived, or with .1, .2, ...
# before .archived when that name exists, chosen by exclusive create (link);
# an existing archive is never overwritten.
#
# Test hooks (bin/fleet-selftest.sh only): FLEET_TASK_SELFTEST_KILLPOINT =
# holding-lock | update-after-tmp | claim-after-tmp makes this process SIGKILL
# itself at that point, to prove the crash guarantees above.
# FLEET_TASK_SELFTEST_PAUSE=<point>:<dir> (point holding-lock or
# unlock-inspected) creates <dir>/<point>.paused there and waits (at most 30 s)
# for <dir>/<point>.go, to interleave processes deterministically.

set -euo pipefail

command -v python3 >/dev/null 2>&1 || { echo "error: task ledger: python3 is required (it is already a kit dependency)" >&2; exit 2; }

FT_PY=""
# The core, as one Python program: exclusive create (os.link), rename, fsync
# and one read of every file's bytes. Never sourced or evaluated from data.
read -r -d '' FT_PY <<'PY' || true
import calendar, errno, fcntl, json, os, re, shutil, signal, stat, subprocess, sys, tempfile, time

os.umask(0o077)

class Done(Exception):
    def __init__(self, code):
        Exception.__init__(self, code)
        self.code = code

def clean(s):
    s = re.sub(r"[\x00-\x1f\x7f]", "?", str(s))
    return s if s else "-"

def say(msg):
    sys.stderr.write(clean(msg) + "\n")

def die(code, msg):
    say(msg)
    raise Done(code)

def err(msg):
    die(2, "error: task ledger: " + msg)

def refuse(msg):
    die(4, "REFUSED: " + msg)

def now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())

NAME_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}")
SLUG_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,127}")
ISSUE_RE = re.compile(r"[A-Z][A-Z0-9]{0,9}-[1-9][0-9]{0,8}")
TOKEN_RE = re.compile(r"[A-Za-z0-9._:@+-]{1,200}")
OWNER_RE = re.compile(r"[A-Za-z0-9._:@+-]{1,128}")
TIME_RE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")
SHA_RE = re.compile(r"[0-9a-f]{7,64}")
MODEL_RE = re.compile(r"[A-Za-z0-9._/:@+-]{1,200}")
TIER_RE = re.compile(r"[A-Za-z0-9_-]{1,16}")
BRANCH_RE = re.compile(r"[A-Za-z0-9._/+-]{1,255}")
HANDLE_RE = re.compile(r"(t3code|cmux|rex|mock):[!-~]{1,500}")
WORKTREE_RE = re.compile(r"/[ -~]{0,4095}")
PR_RE = re.compile(r"https://[A-Za-z0-9._/:@+-]{1,500}")
REX_BLOCK_RE = re.compile(r"block:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
REX_SERVER_RE = re.compile(r"unix:///[A-Za-z0-9._/%~+-]+")

CLASSES = ("internal", "client-confidential", "restricted")
HARNESSES = ("claude", "codex", "pi")
PROVIDERS = ("anthropic", "openai", "openrouter", "lmstudio")
PHASES = ("dispatched", "verifying", "follow-up", "in-review", "merged", "closed", "abandoned")
TERMINAL = ("closed", "abandoned")
TRANSITIONS = {
    "dispatched": ("verifying", "abandoned"),
    "verifying": ("follow-up", "in-review", "abandoned"),
    "follow-up": ("verifying", "abandoned"),
    "in-review": ("follow-up", "merged", "abandoned"),
    "merged": ("closed",),
    "closed": (),
    "abandoned": (),
}
DELIVERIES = ("not-required", "pending", "approved", "delivered")
DELIVERY_TRANSITIONS = {
    "not-required": ("pending",),
    "pending": ("approved",),
    "approved": ("delivered", "pending"),
    "delivered": (),
}
KINDS = ("human", "engineering-agent", "business-agent")
ACTOR_HARNESSES = ("claude", "pi", "-")
FIELDS = ("client", "slug", "issue", "class", "tier", "harness", "provider", "model", "handle",
          "worktree", "branch", "base", "phase", "delivery", "owner", "created", "updated", "pr", "approval")
# Evidence kinds stored as evidence= lines, and the fields after the kind.
EVIDENCE_LINES = {"merge": (SHA_RE, TOKEN_RE, TIME_RE), "delivery": (TOKEN_RE, TOKEN_RE)}
APPROVAL_FIELDS = (TOKEN_RE, TOKEN_RE, TIME_RE, TOKEN_RE)
# The retry counter (LYS-794): optional, after approval, written only when set.
OPTIONAL_FIELDS = ("retry",)
RETRY_COUNT_RE = re.compile(r"[1-9][0-9]{0,2}")
RETRY_FIELDS = (RETRY_COUNT_RE, TIME_RE)
RETRY_REASON_RE = re.compile(r"[a-z][a-z0-9-]{0,31}")
FLEET_RETRY_MAX_PER_TASK = 2

def fields_ok(value, rxs):
    parts = value.split(" ")
    if len(parts) != len(rxs):
        return "has %d fields, not exactly %d" % (len(parts), len(rxs))
    for i, (p, rx) in enumerate(zip(parts, rxs), 1):
        if p == "":
            return "field %d is empty" % i
        if not rx.fullmatch(p):
            return "field %d is not valid" % i
    return None

def check_value(key, v):
    """None when V is a valid value for KEY, else why not."""
    if v == "":
        return "empty value"
    if key == "evidence":
        kind = v.split(" ", 1)[0]
        if kind not in EVIDENCE_LINES:
            return "unknown evidence kind '%s'" % kind
        return fields_ok(v[len(kind) + 1:] if " " in v else "", EVIDENCE_LINES[kind])
    if key == "approval":
        return None if v == "-" else fields_ok(v, APPROVAL_FIELDS)
    if key == "retry":
        return None if v == "-" else fields_ok(v, RETRY_FIELDS)
    if " " in v and key != "worktree":
        return "has more than one field"
    simple = {
        "client": NAME_RE, "slug": SLUG_RE, "issue": ISSUE_RE, "tier": TIER_RE, "model": MODEL_RE,
        "branch": BRANCH_RE, "created": TIME_RE, "updated": TIME_RE,
    }
    if key in simple:
        return None if simple[key].fullmatch(v) else "is not valid"
    enums = {"class": CLASSES, "harness": HARNESSES, "provider": PROVIDERS, "phase": PHASES, "delivery": DELIVERIES}
    if key in enums:
        return None if v in enums[key] else "unknown %s '%s'" % (key, v)
    optional = {"handle": HANDLE_RE, "worktree": WORKTREE_RE, "base": SHA_RE, "owner": OWNER_RE, "pr": PR_RE}
    if key in optional:
        return None if v == "-" or optional[key].fullmatch(v) else "is not valid"
    return "unknown key '%s'" % key

# ── paths and permissions ───────────────────────────────────────────────────
def ledger_dir():
    d = os.environ.get("FLEET_TASK_DIR", "")
    if d == "":
        home = os.environ.get("HOME", "")
        if home == "":
            err("HOME and FLEET_TASK_DIR are both unset — no ledger directory")
        d = os.path.join(home, ".local", "state", "fleet-tasks")
    if not os.path.isabs(d) or re.search(r"[\x00-\x1f\x7f]", d):
        err("FLEET_TASK_DIR '%s' is not an absolute path" % d)
    return os.path.normpath(d)

def private_why(st, what, path, want):
    if stat.S_ISLNK(st.st_mode):
        return "%s %s is a symlink" % (what, path)
    if want == "dir" and not stat.S_ISDIR(st.st_mode):
        return "%s %s is not a directory" % (what, path)
    if want == "file" and not stat.S_ISREG(st.st_mode):
        return "%s %s is not a regular file" % (what, path)
    if st.st_uid != os.getuid():
        return "%s %s is not owned by you" % (what, path)
    if st.st_mode & 0o077:
        return "%s %s has mode %04o, wider than %s — refused; after checking nobody else wrote to it: chmod %s %s" % (
            what, path, stat.S_IMODE(st.st_mode), "0700" if want == "dir" else "0600",
            "700" if want == "dir" else "600", path)
    return None

def check_dir(path, create, what="the ledger directory"):
    """True when PATH is a private directory; False when missing and not CREATE."""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        if not create:
            return False
        try:
            parent = os.path.dirname(path)
            if not os.path.isdir(parent):
                os.makedirs(parent, 0o700)
            os.mkdir(path, 0o700)
        except FileExistsError:
            pass
        except OSError as e:
            err("cannot create %s %s: %s" % (what, path, e.strerror))
        st = os.lstat(path)
    why = private_why(st, what, path, "dir")
    if why:
        err(why)
    return True

def read_private(path, what):
    """The bytes of a private regular file (one read, no symlink), or None when missing."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except FileNotFoundError:
        return None
    except OSError as e:
        if e.errno == errno.ELOOP:
            err("%s %s is a symlink" % (what, path))
        err("cannot read %s %s: %s" % (what, path, e.strerror))
    try:
        why = private_why(os.fstat(fd), what, path, "file")
        if why:
            err(why)
        chunks = []
        while True:
            b = os.read(fd, 65536)
            if not b:
                break
            chunks.append(b)
        return b"".join(chunks)
    finally:
        os.close(fd)

def fsync_dir(d):
    try:
        fd = os.open(d, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        pass

def killpoint(name):
    if os.environ.get("FLEET_TASK_SELFTEST_KILLPOINT", "") == name:
        os.kill(os.getpid(), signal.SIGKILL)

def pausepoint(name):
    v = os.environ.get("FLEET_TASK_SELFTEST_PAUSE", "")
    if ":" not in v or v.split(":", 1)[0] != name:
        return
    d = v.split(":", 1)[1]
    with open(os.path.join(d, name + ".paused"), "w") as fh:
        fh.write("%d\n" % os.getpid())
    deadline = time.time() + 30
    while not os.path.exists(os.path.join(d, name + ".go")) and time.time() < deadline:
        time.sleep(0.05)

# The gate: an exclusive flock on {ledger}/.gate (header). Re-entrant within
# this process; the kernel drops it when the process exits.
GATE = {"dir": None, "fd": -1, "depth": 0}

class gate(object):
    def __enter__(self):
        if GATE["depth"] == 0:
            p = os.path.join(GATE["dir"], ".gate")
            try:
                fd = os.open(p, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
            except OSError as e:
                err("cannot open the lock gate %s: %s" % (p, e.strerror))
            why = private_why(os.fstat(fd), "the lock gate", p, "file")
            if why:
                os.close(fd)
                err(why)
            fcntl.flock(fd, fcntl.LOCK_EX)
            GATE["fd"] = fd
        GATE["depth"] += 1
        return self

    def __exit__(self, *exc):
        GATE["depth"] -= 1
        if GATE["depth"] == 0:
            fcntl.flock(GATE["fd"], fcntl.LOCK_UN)
            os.close(GATE["fd"])
            GATE["fd"] = -1
        return False

# ── records ─────────────────────────────────────────────────────────────────
def parse_task(task):
    if task.count("/") != 1:
        refuse_usage("a task is named {client}/{slug}, got '%s'" % task)
    c, s = task.split("/")
    if not NAME_RE.fullmatch(c) or not SLUG_RE.fullmatch(s):
        refuse_usage("'%s' is not a task name ({client}/{slug}: [A-Za-z0-9][A-Za-z0-9_-]*)" % task)
    return c, s

def refuse_usage(msg):
    die(2, "error: " + msg)

class Ledger(object):
    def __init__(self):
        self.dir = ledger_dir()
        GATE["dir"] = self.dir

    def cdir(self, client):
        return os.path.join(self.dir, client)

    def path(self, client, slug, ext):
        return os.path.join(self.dir, client, slug + ext)

def parse_record(data, path, client=None, slug=None):
    """(record dict, evidence list) from DATA, or a damaged-record error naming PATH."""
    def bad(n, why):
        err("damaged record %s (%s%s) — refused, nothing was changed or rewritten" % (
            path, "line %d: " % n if n else "", why))
    if b"\x00" in data:
        bad(data[:data.index(b"\x00")].count(b"\n") + 1, "NUL byte")
    if not data.endswith(b"\n"):
        bad(data.count(b"\n") + 1, "no final newline")
    rec, ev = {}, []
    for n, raw in enumerate(data[:-1].split(b"\n"), 1):
        if b"\r" in raw:
            bad(n, "carriage return")
        if any(c < 0x20 or c > 0x7e for c in bytearray(raw)):
            bad(n, "control or non-ASCII byte")
        line = raw.decode("ascii")
        if "=" not in line:
            bad(n, "not key=value")
        k, v = line.split("=", 1)
        if k not in FIELDS and k not in OPTIONAL_FIELDS and k != "evidence":
            bad(n, "unknown key '%s'" % k)
        if k in rec:
            bad(n, "key '%s' appears twice" % k)
        why = check_value(k, v)
        if why:
            bad(n, "%s %s" % (k, why))
        if k == "evidence":
            ev.append(v)
        else:
            rec[k] = v
    missing = [k for k in FIELDS if k not in rec]
    if missing:
        bad(0, "missing key(s): %s" % " ".join(missing))
    for k in OPTIONAL_FIELDS:
        rec.setdefault(k, "-")
    if client is not None and (rec["client"], rec["slug"]) != (client, slug):
        bad(0, "names task %s/%s, not %s/%s" % (rec["client"], rec["slug"], client, slug))
    return rec, ev

def serialize(rec, ev):
    out = []
    for k in FIELDS:
        why = check_value(k, rec[k])
        if why:
            err("refusing to write %s=%s: %s" % (k, rec[k], why))
        out.append("%s=%s\n" % (k, rec[k]))
    for k in OPTIONAL_FIELDS:
        v = rec.get(k, "-")
        why = check_value(k, v)
        if why:
            err("refusing to write %s=%s: %s" % (k, v, why))
        if v != "-":
            out.append("%s=%s\n" % (k, v))
    for v in ev:
        why = check_value("evidence", v)
        if why:
            err("refusing to write evidence=%s: %s" % (v, why))
        out.append("evidence=%s\n" % v)
    return "".join(out).encode("ascii")

def load(L, client, slug, required=True):
    p = L.path(client, slug, ".task")
    if not check_dir(L.dir, False) or not check_dir(L.cdir(client), False, "the client directory"):
        data = None
    else:
        data = read_private(p, "the record")
    if data is None:
        if required:
            refuse("no ledger record for task %s/%s (%s)" % (client, slug, p))
        return None, None
    return parse_record(data, p, client, slug)

def all_records(L):
    """Every current record, validated: [(path, rec, ev)]. Any damaged one is fatal."""
    out = []
    if not check_dir(L.dir, False):
        return out
    for c in sorted(os.listdir(L.dir)):
        if c.startswith(".") or not NAME_RE.fullmatch(c):
            continue
        cd = L.cdir(c)
        check_dir(cd, False, "the client directory")
        for f in sorted(os.listdir(cd)):
            if f.startswith(".") or not f.endswith(".task"):
                continue
            s = f[:-5]
            p = os.path.join(cd, f)
            if not SLUG_RE.fullmatch(s):
                err("unexpected record name %s — refused" % p)
            data = read_private(p, "the record")
            if data is None:
                continue
            rec, ev = parse_record(data, p, c, s)
            out.append((p, rec, ev))
    return out

def write_atomic(path, data):
    d, base = os.path.split(path)
    fd, tmp = tempfile.mkstemp(prefix="." + base[:-5] + ".rec.", dir=d)
    try:
        os.fchmod(fd, 0o600)
        os.write(fd, data)
        os.fsync(fd)
        os.close(fd)
        fd = -1
        killpoint("update-after-tmp")
        os.rename(tmp, path)
        tmp = None
        fsync_dir(d)
    except OSError as e:
        err("could not write %s: %s — the old record is unchanged" % (path, e.strerror))
    finally:
        if fd >= 0:
            os.close(fd)
        if tmp is not None:
            try:
                os.unlink(tmp)
            except OSError:
                pass

# ── locks ───────────────────────────────────────────────────────────────────
HELD = []

def proc_start(pid):
    """'live start-time', 'gone', or 'unknown' for PID."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return "gone", ""
    except PermissionError:
        pass
    except OSError:
        return "unknown", ""
    try:
        r = subprocess.run(["ps", "-o", "lstart=", "-p", str(pid)], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           env=dict(os.environ, LC_ALL="C"), timeout=10)
    except (OSError, subprocess.SubprocessError):
        return "unknown", ""
    start = "_".join(r.stdout.decode("ascii", "replace").split())
    if r.returncode == 0 and start:
        return "live", start
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return "gone", ""
    except OSError:
        pass
    return "unknown", ""

def lock_info(path):
    """None when no lock; else (state, pid, start, task, raw) with state live|gone|unknown."""
    data = read_private(path, "the lock")
    if data is None:
        return None
    m = re.fullmatch(rb"pid=([1-9][0-9]{0,9})\nstart=([!-~]{1,80})\ntask=([!-~]{1,200})\n", data)
    if not m:
        return ("unknown", 0, "", "?", data)
    pid, start, task = int(m.group(1)), m.group(2).decode(), m.group(3).decode()
    st, now_start = proc_start(pid)
    if st == "live" and now_start != start:
        st = "gone"   # the pid was reused by another process
    return (st, pid, start, task, data)

def describe_lock(path, info, task):
    """One sentence for a lock that stops TASK; names the task the holder was working on."""
    st, pid, start, holder = info[0], info[1], info[2], info[3]
    what = "the claim lock" if os.path.basename(path) == ".claims.lock" else "the lock"
    if st == "live":
        return "%s: %s %s is held by pid %d (started %s, working on %s), still running — try again when it finishes. Nothing was changed." % (
            task, what, path, pid, start, holder)
    if st == "gone":
        return ("%s: LEFTOVER %s %s of task %s — its holder pid %d (started %s) is gone. Nothing was changed; it is not "
                "broken automatically. Clear it with: bin/fleet-task.sh unlock %s" % (task, what, path, holder, pid, start, holder))
    return ("%s: %s %s has a holder that cannot be determined (%s). Nothing was changed; it is not broken "
            "automatically — check the pid it names by hand" % (task, what, path, "unreadable holder" if not pid else "pid %d" % pid))

def lock_wait():
    v = os.environ.get("FLEET_TASK_LOCK_WAIT", "5")
    if not re.fullmatch(r"[0-9]{1,2}", v):
        err("FLEET_TASK_LOCK_WAIT must be 0-99 seconds, got '%s'" % v)
    return int(v)

MY_START = None

def acquire(path, task):
    global MY_START
    if MY_START is None:
        st, MY_START = proc_start(os.getpid())
        if st != "live":
            err("cannot read this process's start time (ps) — no lock taken")
    body = ("pid=%d\nstart=%s\ntask=%s\n" % (os.getpid(), MY_START, task)).encode("ascii")
    d = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(prefix="." + os.path.basename(path) + ".", dir=d)
    try:
        os.fchmod(fd, 0o600)
        os.write(fd, body)
        os.fsync(fd)
    finally:
        os.close(fd)
    deadline = time.time() + lock_wait()
    try:
        while True:
            try:
                with gate():
                    os.link(tmp, path)
                HELD.append((path, body))
                return
            except FileExistsError:
                info = lock_info(path)
                if info is None:
                    continue
                if info[0] == "live" and time.time() < deadline:
                    time.sleep(0.05)
                    continue
                refuse(describe_lock(path, info, task))
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass

def release(path):
    for i, (p, body) in enumerate(HELD):
        if p == path:
            try:
                fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW)
                try:
                    cur = os.read(fd, 4096)
                finally:
                    os.close(fd)
                if cur == body:
                    os.unlink(p)
            except OSError:
                pass
            del HELD[i]
            return

def release_all():
    while HELD:
        release(HELD[-1][0])

# ── caller, actor, events ───────────────────────────────────────────────────
def caller_id(opt_owner, required):
    rb = os.environ.get("REX_BLOCK", "")
    if rb:
        if not OWNER_RE.fullmatch(rb):
            err("REX_BLOCK '%s' is not a valid owner id" % rb)
        if opt_owner and opt_owner != rb:
            refuse_usage("--owner %s differs from REX_BLOCK %s: the owner is the Rex block when REX_BLOCK is set" % (opt_owner, rb))
        return rb
    if opt_owner:
        if not OWNER_RE.fullmatch(opt_owner):
            refuse_usage("--owner '%s' is not a valid id ([A-Za-z0-9._:@+-], at most 128)" % opt_owner)
        return opt_owner
    if required:
        refuse("no caller identity: REX_BLOCK is not set and no --owner <id> was given. Nothing was changed.")
    return None

def actor():
    k = os.environ.get("FLEET_ACTOR_KIND", "")
    if k == "":
        refuse("no actor kind: set FLEET_ACTOR_KIND=human|engineering-agent|business-agent (declared by the caller; "
               "the ledger records it and does not prove it). Nothing was changed.")
    if k not in KINDS:
        refuse("FLEET_ACTOR_KIND '%s' is not one of human|engineering-agent|business-agent. Nothing was changed." % k)
    h = os.environ.get("FLEET_ACTOR_HARNESS", "") or "-"
    if h not in ACTOR_HARNESSES:
        refuse("FLEET_ACTOR_HARNESS '%s' is not one of claude|pi|-. Nothing was changed." % h)
    return k, h

def event(L, client, slug, act, who, command, old, new, detail):
    p = L.path(client, slug, ".events")
    line = "\t".join(clean(x) for x in (now(), act[0], act[1], who or "-", command, old, new, detail)) + "\n"
    try:
        fd = os.open(p, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    except OSError as e:
        die(1, "error: task ledger: the change to %s/%s was made, but its event line could not be written to %s: %s"
            % (client, slug, p, e.strerror))
    try:
        why = private_why(os.fstat(fd), "the event log", p, "file")
        if why:
            die(1, "error: task ledger: the change to %s/%s was made, but its event line was not written: %s" % (client, slug, why))
        os.write(fd, line.encode("ascii", "replace"))
    finally:
        os.close(fd)

# ── rex liveness (read-only) ────────────────────────────────────────────────
REX_APP_BIN_DEFAULT = "/Applications/Rex Beta.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"

def rex_app_bin_candidates():
    """The same list, in the same order, as drivers/_contract.sh rex_app_bin_candidates."""
    one = os.environ.get("FLEET_REX_APP_BIN", "")
    if one:
        return [one]
    out = []
    home = os.environ.get("HOME", "")
    if home:
        out.append(home + "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex")
    out.append("/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex")
    out.append(REX_APP_BIN_DEFAULT)
    return out

def rex_bin():
    b = os.environ.get("FLEET_REX_BIN", "")
    if b:
        return b if os.path.isfile(b) and os.access(b, os.X_OK) else None
    w = shutil.which("rex")
    if w:
        return w
    for b in rex_app_bin_candidates():
        if os.path.isfile(b) and os.access(b, os.X_OK):
            return b
    return None

def owner_liveness(owner):
    """('live'|'gone'|'unknown', why)."""
    if not REX_BLOCK_RE.fullmatch(owner):
        return "unknown", "owner %s is not a Rex block id" % owner
    b = rex_bin()
    if b is None:
        return "unknown", "no usable rex CLI (FLEET_REX_BIN, PATH, the Rex app)"
    server = os.environ.get("FLEET_REX_SERVER", "")
    if server and not REX_SERVER_RE.fullmatch(server):
        return "unknown", "FLEET_REX_SERVER '%s' is not a unix:// socket address" % server
    cmd = [b, "--autostart=false"] + (["-S", server] if server else []) + ["block", "ls", "-s", owner, "--json"]
    env = dict(os.environ)
    env.pop("REX_SERVER", None)
    try:
        r = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           env=env, timeout=15)
    except (OSError, subprocess.SubprocessError) as e:
        return "unknown", "rex could not be run (%s)" % e.__class__.__name__
    errline = (r.stderr.decode("utf-8", "replace").strip().splitlines() or [""])[0][:200]
    if r.returncode == 0:
        try:
            ids = [x.get("block_id") for x in (json.loads(r.stdout.decode("utf-8")).get("blocks") or [])
                   if isinstance(x, dict)]
        except (ValueError, AttributeError):
            return "unknown", "rex block ls gave an unreadable answer"
        if owner in ids:
            return "live", "rex lists %s" % owner
        return "unknown", "rex answered without listing %s" % owner
    if r.returncode == 3 and "not found" in errline:
        return "gone", "rex: %s" % errline
    return "unknown", "rex block ls exited %d: %s" % (r.returncode, errline or "no message")

# ── argument parsing ────────────────────────────────────────────────────────
def take_opts(args, names, flags=()):
    """Split ARGS into positionals and --name value options (NAMES) / --flags."""
    pos, opts = [], {}
    i = 0
    while i < len(args):
        a = args[i]
        if a in flags:
            opts[a] = True
            i += 1
        elif a in names:
            if i + 1 >= len(args):
                refuse_usage("%s needs a value" % a)
            if a in opts:
                refuse_usage("%s given twice" % a)
            opts[a] = args[i + 1]
            i += 2
        elif a.startswith("--"):
            refuse_usage("unknown option %s" % a)
        else:
            pos.append(a)
            i += 1
    return pos, opts

USAGE = ("usage: fleet-task.sh list | show <task> | phase <task> <phase> | own <task> | release <task> | "
         "takeover <task> [--zach-override] | delivery <task> <value> | evidence <task> <kind> <ref...> | "
         "unlock <task>   (any command: --owner <id>; a task is {client}/{slug})")

def need(pos, n, cmd):
    if len(pos) != n:
        refuse_usage("%s takes %d argument(s). %s" % (cmd, n, USAGE))

# ── commands ────────────────────────────────────────────────────────────────
def require_owner(rec, who, cmd, task):
    if rec["owner"] == "-":
        refuse("%s on %s: the task has no owner — take it first with: bin/fleet-task.sh own %s. Nothing was changed." % (cmd, task, task))
    if who != rec["owner"]:
        refuse("%s on %s: you (%s) are not its owner — the owner is %s. Nothing was changed. "
               "A stale owner is replaced only with: bin/fleet-task.sh takeover %s" % (cmd, task, who, rec["owner"], task))

def require_open(rec, cmd, task):
    if rec["phase"] in TERMINAL:
        refuse("%s on %s: the task is %s; the ledger keeps it as history. Nothing was changed." % (cmd, task, rec["phase"]))

def update(L, task, cmd, opt_owner, mutate):
    """Lock, read, MUTATE(rec, ev, who) -> (old, new, detail), write, log."""
    client, slug = parse_task(task)
    act = actor()
    who = caller_id(opt_owner, True)
    if not check_dir(L.dir, False) or not check_dir(L.cdir(client), False, "the client directory"):
        refuse("no ledger record for task %s (%s)" % (task, L.path(client, slug, ".task")))
    lock = L.path(client, slug, ".lock")
    acquire(lock, task)
    killpoint("holding-lock")
    pausepoint("holding-lock")
    rec, ev = load(L, client, slug)
    old, new, detail = mutate(rec, ev, who)
    rec["updated"] = now()
    write_atomic(L.path(client, slug, ".task"), serialize(rec, ev))
    event(L, client, slug, act, who, cmd, old, new, detail)
    release(lock)
    print("ledger: %s %s: %s -> %s" % (task, cmd, old, new))

def cmd_phase(L, pos, opts):
    need(pos, 2, "phase")
    task, new = pos
    if new not in PHASES:
        refuse_usage("unknown phase '%s' (one of %s)" % (new, " ".join(PHASES)))
    def m(rec, ev, who):
        require_owner(rec, who, "phase", task)
        old = rec["phase"]
        if new not in TRANSITIONS[old]:
            refuse("phase %s -> %s is not an allowed transition for %s (from %s: %s). Nothing was changed." % (
                old, new, task, old, " | ".join(TRANSITIONS[old]) or "none, it is terminal"))
        if new == "closed" and rec["delivery"] not in ("not-required", "delivered"):
            refuse("%s cannot close: delivery is %s; closed needs delivery not-required or delivered "
                   "(merge is not delivery). Nothing was changed." % (task, rec["delivery"]))
        rec["phase"] = new
        return old, new, "-"
    update(L, task, "phase", opts.get("--owner"), m)

def cmd_own(L, pos, opts):
    need(pos, 1, "own")
    task = pos[0]
    def m(rec, ev, who):
        require_open(rec, "own", task)
        if rec["owner"] != "-":
            refuse("own on %s: it is owned by %s; an owned task changes owner only through "
                   "bin/fleet-task.sh takeover %s. Nothing was changed." % (task, rec["owner"], task))
        rec["owner"] = who
        return "-", who, "-"
    update(L, task, "own", opts.get("--owner"), m)

def cmd_release(L, pos, opts):
    need(pos, 1, "release")
    task = pos[0]
    def m(rec, ev, who):
        require_owner(rec, who, "release", task)
        require_open(rec, "release", task)
        rec["owner"] = "-"
        return who, "-", "-"
    update(L, task, "release", opts.get("--owner"), m)

def cmd_takeover(L, pos, opts):
    need(pos, 1, "takeover")
    task = pos[0]
    override = bool(opts.get("--zach-override"))
    def m(rec, ev, who):
        require_open(rec, "takeover", task)
        prev = rec["owner"]
        if prev == "-":
            refuse("takeover on %s: the task has no owner — use bin/fleet-task.sh own %s. Nothing was changed." % (task, task))
        if prev == who:
            refuse("takeover on %s: you (%s) already own it. Nothing was changed." % (task, who))
        if override:
            reason = "zach-override"
        else:
            st, why = owner_liveness(prev)
            if st == "live":
                refuse("takeover on %s: the owner %s is still alive (%s). Nothing was changed." % (task, prev, why))
            if st != "gone":
                refuse("takeover on %s: the owner %s cannot be shown to be gone (%s). Nothing was changed; "
                       "only Zach may override with --zach-override." % (task, prev, why))
            reason = "owner block gone (%s)" % why
        rec["owner"] = who
        return prev, who, "previous owner %s; %s" % (prev, reason)
    update(L, task, "takeover", opts.get("--owner"), m)

def cmd_delivery(L, pos, opts):
    need(pos, 2, "delivery")
    task, new = pos
    if new not in DELIVERIES:
        refuse_usage("unknown delivery '%s' (one of %s)" % (new, " ".join(DELIVERIES)))
    def m(rec, ev, who):
        require_owner(rec, who, "delivery", task)
        require_open(rec, "delivery", task)
        old = rec["delivery"]
        if new not in DELIVERY_TRANSITIONS[old]:
            refuse("delivery %s -> %s is not an allowed transition for %s (from %s: %s). Nothing was changed." % (
                old, new, task, old, " | ".join(DELIVERY_TRANSITIONS[old]) or "none, it is final"))
        rec["delivery"] = new
        return old, new, "-"
    update(L, task, "delivery", opts.get("--owner"), m)

def cmd_evidence(L, pos, opts):
    if len(pos) < 3:
        refuse_usage("evidence takes <task> <kind> <reference...>. %s" % USAGE)
    task, kind, refs = pos[0], pos[1], pos[2:]
    value = " ".join(refs)
    if kind == "pr":
        if len(refs) != 1 or not PR_RE.fullmatch(refs[0]):
            refuse_usage("evidence pr takes one https:// pull request URL")
    elif kind == "execution-approval":
        why = fields_ok(value, APPROVAL_FIELDS) if all(refs) else "an empty field"
        if why:
            refuse_usage("evidence execution-approval takes <linear-event-id> <approver> <time YYYY-MM-DDTHH:MM:SSZ> <scope-hash>: %s" % why)
    elif kind in EVIDENCE_LINES:
        why = fields_ok(value, EVIDENCE_LINES[kind]) if all(refs) else "an empty field"
        if why:
            refuse_usage("evidence %s takes %s: %s" % (kind, "<commit> <merged-by> <time YYYY-MM-DDTHH:MM:SSZ>"
                                                       if kind == "merge" else "<linear-comment-or-event-id> <author>", why))
    else:
        refuse_usage("unknown evidence kind '%s' (pr | merge | delivery | execution-approval)" % kind)
    def m(rec, ev, who):
        require_owner(rec, who, "evidence", task)
        require_open(rec, "evidence", task)
        if kind == "pr":
            old = rec["pr"]
            rec["pr"] = value
            return old, value, "pr reference (re-check it; not an approval)"
        if kind == "execution-approval":
            old = rec["approval"]
            rec["approval"] = value
            return old, value, "execution-approval reference (re-check it; not an approval)"
        line = kind + " " + value
        if line in ev:
            refuse("evidence on %s: '%s' is already recorded. Nothing was changed." % (task, line))
        ev.append(line)
        return "-", line, "%s reference (re-check it; not an approval)" % kind
    update(L, task, "evidence", opts.get("--owner"), m)

def cmd_unlock(L, pos, opts):
    need(pos, 1, "unlock")
    task = pos[0]
    client, slug = parse_task(task)
    act = actor()
    who = caller_id(opts.get("--owner"), False)
    if not check_dir(L.dir, False):
        print("ledger: %s has no lock" % task)
        return
    has_cdir = check_dir(L.cdir(client), False, "the client directory")
    if has_cdir:
        load(L, client, slug, required=False)   # a damaged record is refused here too
    cleared = []
    candidates = [(os.path.join(L.dir, ".claims.lock"), "claim lock")]
    if has_cdir:
        candidates.insert(0, (L.path(client, slug, ".lock"), "task lock"))
    # Under the gate from inspection to removal: no lock can be created or
    # removed by anyone else in between (header, FOLLOWUP-1 #2).
    with gate():
        for path, what in candidates:
            info = lock_info(path)
            if info is None:
                continue
            if what == "claim lock" and info[3] != task:
                continue
            if info[0] == "live":
                refuse("unlock %s: the %s %s is held by pid %d (started %s), which is still running. Nothing was changed."
                       % (task, what, path, info[1], info[2]))
            if info[0] != "gone":
                refuse("unlock %s: the holder of the %s %s cannot be determined, so it is not provably gone. Nothing was "
                       "changed; check it by hand." % (task, what, path))
            pausepoint("unlock-inspected")
            if read_private(path, "the lock") == info[4]:
                os.unlink(path)
                cleared.append("%s (pid %d, started %s, gone)" % (what, info[1], info[2]))
    if not cleared:
        print("ledger: %s has no lock" % task)
        return
    if has_cdir:
        event(L, client, slug, act, who, "unlock", "locked", "-", "; ".join(cleared))
    print("ledger: %s unlocked: %s" % (task, "; ".join(cleared)))

def lock_note(L, client, slug):
    info = lock_info(L.path(client, slug, ".lock"))
    if info is None:
        return "none"
    if info[0] == "live":
        return "held by pid %d (started %s), running" % (info[1], info[2])
    if info[0] == "gone":
        return "LEFTOVER — holder pid %d (started %s) is gone; clear it with bin/fleet-task.sh unlock %s/%s" % (
            info[1], info[2], client, slug)
    return "UNKNOWN holder — not broken automatically; check it by hand"

def cmd_list(L, pos, opts):
    need(pos, 0, "list")
    recs = all_records(L)
    print("# task\tissue\tphase\tdelivery\towner\thandle")
    for p, rec, ev in recs:
        if rec["phase"] in TERMINAL:
            continue
        task = "%s/%s" % (rec["client"], rec["slug"])
        print("\t".join((task, rec["issue"], rec["phase"], rec["delivery"], rec["owner"], rec["handle"])))
        note = lock_note(L, rec["client"], rec["slug"])
        if note != "none":
            say("note: %s lock: %s" % (task, note))

def cmd_show(L, pos, opts):
    need(pos, 1, "show")
    client, slug = parse_task(pos[0])
    rec, ev = load(L, client, slug)
    print("task: %s/%s" % (client, slug))
    for k in FIELDS + OPTIONAL_FIELDS:
        print("%s=%s" % (k, rec[k]))
    for v in ev:
        print("evidence=%s" % v)
    print("lock: %s" % lock_note(L, client, slug))
    print("worker-state: not stored — %s" % ("bin/fleet-ctl.sh state " + rec["handle"] if rec["handle"] != "-" else "no handle recorded"))

CLAIM_OPTS = ("--client", "--slug", "--issue", "--class", "--tier", "--harness", "--provider", "--model", "--branch",
              "--owner", "--approval-event", "--approval-by", "--approval-time", "--approval-scope")
APPROVAL_OPTS = ("--approval-event", "--approval-by", "--approval-time", "--approval-scope")

def claim_args(args):
    pos, o = take_opts(args, CLAIM_OPTS, ("--check", "--dry-run"))
    if pos:
        refuse_usage("claim takes only options")
    mode = "check" if o.get("--check") else ("dry-run" if o.get("--dry-run") else "claim")
    for k in ("--client", "--slug", "--issue"):
        if not o.get(k):
            refuse_usage("claim needs %s" % k)
    if not NAME_RE.fullmatch(o["--client"]) or not SLUG_RE.fullmatch(o["--slug"]):
        refuse_usage("the ledger needs client [A-Za-z0-9][A-Za-z0-9_-]{0,63} and slug [A-Za-z0-9][A-Za-z0-9_-]{0,127}; "
                     "got '%s' / '%s'" % (o["--client"], o["--slug"]))
    if not ISSUE_RE.fullmatch(o["--issue"]):
        refuse_usage("--issue '%s' is not a Linear issue id such as LYS-789" % o["--issue"])
    given = [k for k in APPROVAL_OPTS if k in o]
    if given and len(given) != 4:
        refuse_usage("the execution-approval reference needs all four of %s, or none" % " ".join(APPROVAL_OPTS))
    approval = "-"
    if given:
        approval = " ".join(o[k] for k in APPROVAL_OPTS)
        why = fields_ok(approval, APPROVAL_FIELDS) if all(o[k] for k in APPROVAL_OPTS) else "an empty value"
        if why:
            refuse_usage("the execution-approval reference (event, approver, time YYYY-MM-DDTHH:MM:SSZ, scope hash) %s" % why)
    if mode != "check":
        for k in ("--class", "--tier", "--harness", "--provider", "--model", "--branch"):
            if not o.get(k):
                refuse_usage("claim needs %s" % k)
    return mode, o, approval

def cmd_claim(L, args):
    mode, o, approval = claim_args(args)
    act = actor()
    who = caller_id(o.get("--owner"), True)
    if mode == "check":
        return
    client, slug, issue = o["--client"], o["--slug"], o["--issue"]
    task = "%s/%s" % (client, slug)
    rec = {
        "client": client, "slug": slug, "issue": issue, "class": o["--class"], "tier": o["--tier"],
        "harness": o["--harness"], "provider": o["--provider"], "model": o["--model"], "handle": "-",
        "worktree": "-", "branch": o["--branch"], "base": "-", "phase": "dispatched",
        "delivery": "not-required" if o["--class"] == "internal" else "pending", "owner": who,
        "created": now(), "updated": "", "pr": "-", "approval": approval,
    }
    rec["updated"] = rec["created"]
    data = serialize(rec, [])   # validates every value before anything is touched
    if mode == "dry-run":
        conflict = find_conflict(L, client, slug, issue)
        if conflict:
            print("ledger: would REFUSE the claim of %s: %s" % (task, conflict))
            raise Done(4)
        print("ledger: would claim %s (issue %s, phase dispatched, delivery %s, owner %s)" % (task, issue, rec["delivery"], who))
        if approval == "-":
            print("ledger-approval: no execution-approval reference would be recorded (not refused on that ground)")
        return
    check_dir(L.dir, True)
    cd = L.cdir(client)
    check_dir(cd, True, "the client directory")
    acquire(os.path.join(L.dir, ".claims.lock"), task)
    lock = L.path(client, slug, ".lock")
    acquire(lock, task)
    conflict = find_conflict(L, client, slug, issue)
    if conflict:
        refuse("claim of %s (issue %s): %s" % (task, issue, conflict))
    path = L.path(client, slug, ".task")
    old, _ = load(L, client, slug, required=False)
    if old is not None:
        archive(path, old)
    fd, tmp = tempfile.mkstemp(prefix="." + slug + ".claim.", dir=cd)
    try:
        os.fchmod(fd, 0o600)
        os.write(fd, data)
        os.fsync(fd)
        os.close(fd)
        fd = -1
        killpoint("claim-after-tmp")
        try:
            os.link(tmp, path)
        except FileExistsError:
            refuse("claim of %s: a record appeared at %s while claiming. Nothing was created." % (task, path))
        fsync_dir(cd)
    finally:
        if fd >= 0:
            os.close(fd)
        try:
            os.unlink(tmp)
        except OSError:
            pass
    event(L, client, slug, act, who, "claim", "-", "dispatched",
          "issue %s; class %s; tier %s; delivery %s; execution-approval %s" % (
              issue, rec["class"], rec["tier"], rec["delivery"],
              "reference " + approval if approval != "-" else "reference not recorded"))
    release(lock)
    release(os.path.join(L.dir, ".claims.lock"))
    print("ledger: claimed %s (issue %s, phase dispatched, delivery %s, owner %s)" % (task, issue, rec["delivery"], who))

def find_conflict(L, client, slug, issue):
    for p, rec, ev in all_records(L):
        if rec["phase"] in TERMINAL:
            continue
        t = "%s/%s" % (rec["client"], rec["slug"])
        if rec["issue"] == issue:
            return "an open ledger record for issue %s exists: %s (phase %s, owner %s)" % (issue, t, rec["phase"], rec["owner"])
        if (rec["client"], rec["slug"]) == (client, slug):
            return "an open ledger record for %s exists (issue %s, phase %s, owner %s)" % (t, rec["issue"], rec["phase"], rec["owner"])
    return None

def archive(path, rec):
    if rec["phase"] not in TERMINAL:
        err("internal: refusing to archive an open record %s" % path)
    stamp = rec["created"].replace("-", "").replace(":", "")
    data = read_private(path, "the record")
    n = 0
    while True:
        dest = path[:-5] + "." + stamp + ("" if n == 0 else ".%d" % n) + ".archived"
        try:
            os.link(path, dest)   # exclusive: an existing archive is never overwritten
            break
        except FileExistsError:
            if read_private(dest, "the archived record") == data:
                break             # already archived (a claim killed between link and unlink)
            n += 1
            if n > 9999:
                err("cannot move %s aside: 10000 archive names in use" % path)
    os.unlink(path)

def cmd_launched(L, pos, opts):
    need(pos, 1, "launched")
    task = pos[0]
    for k in ("--handle", "--worktree", "--branch", "--base"):
        if not opts.get(k):
            refuse_usage("launched needs %s" % k)
    def m(rec, ev, who):
        require_owner(rec, who, "launched", task)
        if rec["phase"] != "dispatched" or rec["handle"] != "-":
            refuse("launched on %s: the record is %s with handle %s, not a fresh claim. Nothing was changed." % (
                task, rec["phase"], rec["handle"]))
        rec["handle"], rec["worktree"], rec["branch"], rec["base"] = (
            opts["--handle"], opts["--worktree"], opts["--branch"], opts["--base"])
        note = "; " + opts["--note"] if opts.get("--note") else ""
        return "-", rec["handle"], "worktree %s; branch %s; base %s%s" % (rec["worktree"], rec["branch"], rec["base"], note)
    update(L, task, "launched", opts.get("--owner"), m)

def cmd_launch_uncertain(L, pos, opts):
    need(pos, 1, "launch-uncertain")
    task = pos[0]
    reason = opts.get("--reason") or ""
    if not reason:
        refuse_usage("launch-uncertain needs --reason")
    def m(rec, ev, who):
        require_owner(rec, who, "launch-uncertain", task)
        if rec["phase"] != "dispatched" or rec["handle"] != "-":
            refuse("launch-uncertain on %s: the record is %s with handle %s, not a fresh claim. Nothing was changed." % (
                task, rec["phase"], rec["handle"]))
        kept, dropped = [], []
        for opt, key in (("--handle", "handle"), ("--worktree", "worktree"), ("--branch", "branch")):
            v = opts.get(opt)
            if not v:
                continue
            if check_value(key, v) is None:
                rec[key] = v
                kept.append("%s %s" % (key, v))
            else:
                dropped.append("%s (invalid, not stored)" % key)
        return "dispatched", "dispatched", "%s; reported %s; kept OPEN until the owner resolves it" % (
            reason, "; ".join(kept + dropped) or "nothing (handle -, worktree -)")
    update(L, task, "launch-uncertain", opts.get("--owner"), m)

def retry_min_wait():
    v = os.environ.get("FLEET_RETRY_MIN_WAIT", "60")
    if not re.fullmatch(r"[0-9]{1,6}", v):
        err("FLEET_RETRY_MIN_WAIT must be 0-999999 seconds, got '%s'" % v)
    return int(v)

def cmd_retried(L, pos, opts):
    need(pos, 0, "retried")
    handle, reason = opts.get("--handle") or "", opts.get("--reason") or ""
    if not HANDLE_RE.fullmatch(handle):
        refuse_usage("retried needs --handle <backend:id>")
    if not RETRY_REASON_RE.fullmatch(reason):
        refuse_usage("retried needs --reason <token> ([a-z][a-z0-9-]{0,31})")
    wait = retry_min_wait()
    who = caller_id(opts.get("--owner"), True)
    found = ["%s/%s" % (r["client"], r["slug"]) for p, r, e in all_records(L)
             if r["handle"] == handle and r["phase"] not in TERMINAL]
    if not found:
        refuse("retry of %s: no open ledger task has that handle — a worker without a ledger record cannot be "
               "retried (closed or abandoned tasks are not retried). Nothing was changed." % handle)
    if len(found) > 1:
        refuse("retry of %s: %d open ledger tasks have that handle (%s). Nothing was changed." % (
            handle, len(found), " ".join(found)))
    task = found[0]
    def m(rec, ev, who_):
        if rec["handle"] != handle:
            refuse("retry on %s: its handle changed to %s while locking. Nothing was changed." % (task, rec["handle"]))
        require_open(rec, "retry", task)
        require_owner(rec, who_, "retry", task)
        old = rec.get("retry", "-")
        count, last = (0, None) if old == "-" else (int(old.split(" ")[0]), old.split(" ")[1])
        if count >= FLEET_RETRY_MAX_PER_TASK:
            refuse("retry on %s: the task already has %d retries (the bound is %d) — report it to Zach. Nothing was changed."
                   % (task, count, FLEET_RETRY_MAX_PER_TASK))
        if last is not None:
            elapsed = int(time.time()) - calendar.timegm(time.strptime(last, "%Y-%m-%dT%H:%M:%SZ"))
            if elapsed < wait:
                refuse("retry on %s: the last retry was %ds ago (at %s); the minimum wait is %ds (FLEET_RETRY_MIN_WAIT). "
                       "Nothing was changed." % (task, elapsed, last, wait))
        rec["retry"] = "%d %s" % (count + 1, now())
        return str(count), str(count + 1), "reason %s; handle %s" % (reason, handle)
    update(L, task, "retry", opts.get("--owner"), m)

def main(argv):
    if not argv or argv[0] in ("-h", "--help", "help"):
        say(USAGE)
        raise Done(0 if argv else 2)
    cmd, rest = argv[0], argv[1:]
    L = Ledger()
    if cmd == "claim":
        return cmd_claim(L, rest)
    names = {
        "list": ((), ()), "show": ((), ()), "phase": ((), ()), "own": ((), ()), "release": ((), ()),
        "takeover": ((), ("--zach-override",)), "delivery": ((), ()), "evidence": ((), ()), "unlock": ((), ()),
        "launched": (("--handle", "--worktree", "--branch", "--base", "--note"), ()),
        "launch-uncertain": (("--reason", "--handle", "--worktree", "--branch"), ()),
        "retried": (("--handle", "--reason"), ()),
    }
    if cmd not in names:
        refuse_usage("unknown command '%s'. %s" % (cmd, USAGE))
    pos, opts = take_opts(rest, ("--owner",) + names[cmd][0], names[cmd][1])
    fn = {
        "list": cmd_list, "show": cmd_show, "phase": cmd_phase, "own": cmd_own, "release": cmd_release,
        "takeover": cmd_takeover, "delivery": cmd_delivery, "evidence": cmd_evidence, "unlock": cmd_unlock,
        "launched": cmd_launched, "launch-uncertain": cmd_launch_uncertain, "retried": cmd_retried,
    }[cmd]
    fn(L, pos, opts)

def on_signal(signum, frame):
    raise Done(128 + signum)

for _s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    signal.signal(_s, on_signal)

code = 0
try:
    main(sys.argv[1:])
except Done as d:
    code = d.code
except OSError as e:
    say("error: task ledger: %s" % e)
    code = 1
finally:
    release_all()
sys.exit(code)
PY

exec python3 -I -c "$FT_PY" "$@"
