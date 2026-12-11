"""hq_status.py — the READ-ONLY fleet status adapter for Lysten HQ (LYS-805).

It answers one question, "what does the fleet look like right now?", from the
three sources that own the facts, and it keeps them apart:

    phase / delivery / owner   the task ledger      bin/fleet-task.sh list, show
    live worker state          the backend          bin/fleet-ctl.sh state <handle>
    completion markers         the inbox directory  existence of a file, never its body

Nothing here writes: no ledger command that changes a record, no prompt, no
kill, no retry, no marker consumed, no file of its own. Each call to
snapshot() is a fresh read; there is no cache, database or daemon.

The result is a plain dict (SCHEMA below) — the seam between this adapter and
whatever presents it. hq_view.py renders it in a terminal today; a future Rex
block can consume `bin/hq.sh status --json` unchanged.

Every value that reaches the snapshot is either produced here from a fixed
vocabulary or validated against the ledger's own shapes and then sanitized
(printable ASCII, bounded length). Worker text (screens, summaries, marker
bodies, stderr of a state query) is never read.
"""

import calendar
import concurrent.futures
import os
import re
import signal
import stat
import subprocess
import time

SCHEMA = 1

PHASES = ("dispatched", "verifying", "follow-up", "in-review", "merged", "closed", "abandoned")
DELIVERIES = ("not-required", "pending", "approved", "delivered")
CLASSES = ("internal", "client-confidential", "restricted")
BACKEND_STATES = ("working", "blocked", "done", "dead")
# What the adapter itself may add when the backend gave no usable answer.
#   no-handle    the ledger has no handle for the task (nothing to ask)
#   unsupported  the backend cannot report state (driver exit 3)
#   unknown      the read failed: non-zero exit, a word outside the
#                vocabulary, or the deadline passed
WORKER_STATES = BACKEND_STATES + ("no-handle", "unsupported", "unknown")

TASK_RE = re.compile(r"([A-Za-z0-9][A-Za-z0-9_-]{0,63})/([A-Za-z0-9][A-Za-z0-9_-]{0,127})")
ISSUE_RE = re.compile(r"[A-Z][A-Z0-9]{0,9}-[1-9][0-9]{0,8}")
HANDLE_RE = re.compile(r"(t3code|cmux|herdr|rex|mock):[!-~]{1,500}")
TIME_RE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")
PR_RE = re.compile(r"https://[!-~]{1,300}")

# The record keys the snapshot carries (a subset of the ledger's; approval,
# evidence, worktree and branch are deliberately left out of the display model).
SHOW_KEYS = ("class", "tier", "harness", "provider", "model", "created", "updated", "pr", "retry")

LEDGER_TIMEOUT = 10.0          # one fleet-task.sh call
STATE_TIMEOUT_DEFAULT = 5.0    # one fleet-ctl.sh state call
STATE_PARALLEL = 4
MAX_TASKS = 200                # hard bound on rows read per refresh


def clean(text, limit=120):
    """Printable ASCII only, one line, at most `limit` characters."""
    out = []
    for ch in str(text if text is not None else ""):
        o = ord(ch)
        out.append(ch if 0x20 <= o < 0x7F else "?")
    s = "".join(out).strip()
    if len(s) > limit:
        s = s[: max(1, limit - 1)] + "~"
    return s if s else "-"


def kit_root():
    """The kit checkout HQ belongs to. HQ_KIT_ROOT is a test hook (hq/selftest.sh)."""
    return os.environ.get("HQ_KIT_ROOT") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def _run(argv, timeout, want_stderr=False, env=None):
    """Run argv in its own process group with a deadline.

    Returns (rc, stdout, stderr). rc is None when the deadline passed (the
    whole group gets TERM, a short grace, then KILL) and -1 when the program
    could not be started. stderr is discarded unless want_stderr.
    """
    try:
        p = subprocess.Popen(
            argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE if want_stderr else subprocess.DEVNULL,
            start_new_session=True, env=env)
    except OSError:
        return -1, "", ""
    try:
        out, err = p.communicate(timeout=timeout)
        return p.returncode, out.decode("utf-8", "replace"), (err or b"").decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        for sig, grace in ((signal.SIGTERM, 1.0), (signal.SIGKILL, 1.0)):
            try:
                os.killpg(p.pid, sig)
            except OSError:
                pass
            try:
                p.communicate(timeout=grace)
                break
            except subprocess.TimeoutExpired:
                continue
        return None, "", ""


def parse_time(s):
    if not isinstance(s, str) or not TIME_RE.fullmatch(s):
        return None
    try:
        return calendar.timegm(time.strptime(s, "%Y-%m-%dT%H:%M:%SZ"))
    except ValueError:
        return None


def read_ledger_list(root):
    """`fleet-task.sh list` -> (rows, lock_notes, note, ok).

    rows: dicts with task, client, slug, issue, phase, delivery, owner,
    handle — every field validated; a line that fails is counted in `note`,
    never shown raw. ok is False only when the ledger could not be read at
    all (then note says why).
    """
    rc, out, err = _run([os.path.join(root, "bin", "fleet-task.sh"), "list"], LEDGER_TIMEOUT, want_stderr=True)
    if rc is None:
        return [], {}, "ledger list timed out after %ds" % LEDGER_TIMEOUT, False
    if rc != 0:
        first = (err.strip().splitlines() or ["no message"])[0]
        return [], {}, "ledger list failed (exit %d): %s" % (rc, clean(first, 160)), False
    rows, bad = [], 0
    for line in out.splitlines():
        if not line or line.startswith("#"):
            continue
        f = line.split("\t")
        m = TASK_RE.fullmatch(f[0]) if len(f) == 6 else None
        if (m is None or not ISSUE_RE.fullmatch(f[1]) or f[2] not in PHASES or f[3] not in DELIVERIES
                or not (f[5] == "-" or HANDLE_RE.fullmatch(f[5]))):
            bad += 1
            continue
        rows.append({"task": f[0], "client": m.group(1), "slug": m.group(2), "issue": f[1], "phase": f[2],
                     "delivery": f[3], "owner": clean(f[4], 80), "handle": f[5]})
    locks = {}
    for line in err.splitlines():
        m = re.match(r"note: (\S+) lock: (.*)$", line)
        if m and TASK_RE.fullmatch(m.group(1)):
            text = m.group(2)
            locks[m.group(1)] = "leftover" if text.startswith("LEFTOVER") else ("unknown" if text.startswith("UNKNOWN") else "held")
    error = None
    if bad:
        error = "%d ledger line(s) had an unexpected shape and are not shown" % bad
    if len(rows) > MAX_TASKS:
        error = "showing the first %d of %d open tasks" % (MAX_TASKS, len(rows))
        rows = rows[:MAX_TASKS]
    return rows, locks, error or "", True


def read_ledger_show(root, task):
    """`fleet-task.sh show <task>` -> (fields, error). Only SHOW_KEYS are kept."""
    rc, out, _ = _run([os.path.join(root, "bin", "fleet-task.sh"), "show", task], LEDGER_TIMEOUT)
    if rc is None:
        return {}, "show timed out"
    if rc != 0:
        return {}, "show failed (exit %d)" % rc
    got = {}
    for line in out.splitlines():
        k, sep, v = line.partition("=")
        if sep and k in SHOW_KEYS and k not in got:
            got[k] = v
    f = {}
    f["class"] = got.get("class") if got.get("class") in CLASSES else "?"
    for k in ("tier", "harness", "provider"):
        f[k] = clean(got.get(k, "?"), 24) if re.fullmatch(r"[A-Za-z0-9_-]{1,24}", got.get(k, "")) else "?"
    f["model"] = clean(got.get("model"), 64) if re.fullmatch(r"[A-Za-z0-9._/:@+-]{1,200}", got.get("model", "")) else "?"
    for k in ("created", "updated"):
        f[k] = got.get(k) if parse_time(got.get(k)) is not None else "?"
    pr = got.get("pr", "-")
    f["pr"] = pr if PR_RE.fullmatch(pr) else "-"
    m = re.fullmatch(r"([0-9]{1,3}) \S+", got.get("retry", "-"))
    f["retries"] = int(m.group(1)) if m else 0
    return f, None


def read_worker_state(root, handle, timeout):
    """`fleet-ctl.sh state <handle>` -> (state, detail). Never raises."""
    if handle == "-":
        return "no-handle", "the ledger has no handle for this task"
    rc, out, _ = _run([os.path.join(root, "bin", "fleet-ctl.sh"), "state", handle], timeout)
    if rc is None:
        return "unknown", "state query timed out after %gs" % timeout
    word = out.strip()
    if rc == 0 and word in BACKEND_STATES:
        return word, ""
    if rc == 3:
        return "unsupported", "this backend cannot report worker state"
    if rc == 0:
        return "unknown", "state query returned a word outside the vocabulary"
    return "unknown", "state query failed (exit %d)" % rc


def marker_name(client, slug):
    return "%s--%s" % (client, slug)


def read_markers(rows, inbox):
    """Completion markers by existence only: task -> finished | gates-failed | ambiguous | none."""
    names = {}
    for r in rows:
        names.setdefault(marker_name(r["client"], r["slug"]).lower(), []).append(r["task"])
    res = {}
    for r in rows:
        base = marker_name(r["client"], r["slug"])
        found = "none"
        for suffix, word in ((".gates-failed", "gates-failed"), (".finished", "finished")):
            p = os.path.join(inbox, base + suffix)
            try:
                st = os.lstat(p)
            except OSError:
                continue
            if stat.S_ISREG(st.st_mode):
                found = word
                break
        if found != "none" and len(names[base.lower()]) > 1:
            found = "ambiguous"
        res[r["task"]] = found
    return res


def review_readiness(phase, worker, marker, pr):
    """One word on where the task stands for REVIEW — derived, never stored.

    ready         in-review with a PR recorded
    no-pr         in-review, but the ledger has no PR reference
    gates-failed  the worker's gates-failed marker exists
    claimed       the worker claims it finished (marker or `done`) and the
                  orchestrator has not picked it up yet — a claim, not a verdict
    verifying     the orchestrator is verifying
    merged        merged, waiting for close-out
    -             nothing to review yet
    """
    if marker == "gates-failed":
        return "gates-failed"
    if phase == "in-review":
        return "ready" if pr != "-" else "no-pr"
    if phase == "merged":
        return "merged"
    if phase == "verifying":
        return "verifying"
    if phase in ("dispatched", "follow-up") and (marker == "finished" or worker == "done"):
        return "claimed"
    return "-"


WAITING_ON_WORKER = ("dispatched", "follow-up", "verifying")


def attention(row):
    """(rank, reason). 0 needs a human, 1 review, 2 working, 3 other."""
    w, phase = row["worker"], row["phase"]
    if row.get("read_error"):
        return 0, "ledger record unreadable"
    if w == "blocked":
        return 0, "worker is blocked"
    if w == "unknown":
        return 0, "worker state unknown"
    if w in ("dead", "no-handle") and phase in WAITING_ON_WORKER:
        return 0, "no live worker" if w == "dead" else "no handle recorded"
    if row["marker"] in ("gates-failed", "ambiguous"):
        return 0, "gates failed" if row["marker"] == "gates-failed" else "ambiguous marker"
    if row.get("lock") in ("leftover", "unknown"):
        return 0, "ledger lock needs a look"
    if row["review"] in ("ready", "no-pr", "claimed"):
        return 1, "review"
    if w == "working":
        return 2, "working"
    return 3, ""


def snapshot(root=None, state_timeout=None, now=None):
    """One fresh, read-only read of the whole fleet. Never raises on bad data."""
    root = root or kit_root()
    if state_timeout is None:
        try:
            state_timeout = float(os.environ.get("HQ_STATE_TIMEOUT", STATE_TIMEOUT_DEFAULT))
        except ValueError:
            state_timeout = STATE_TIMEOUT_DEFAULT
    state_timeout = min(max(state_timeout, 1.0), 60.0)
    t0 = time.time()
    rows, locks, ledger_error, ledger_ok = read_ledger_list(root)
    inbox = os.environ.get("FLEET_INBOX") or os.path.join(os.path.expanduser("~"), "code", "agent-workflow", "orchestrator", "inbox")
    markers = read_markers(rows, inbox)

    def one(r):
        fields, err = read_ledger_show(root, r["task"])
        state, detail = read_worker_state(root, r["handle"], state_timeout)
        return fields, err, state, detail

    tasks = []
    if rows:
        with concurrent.futures.ThreadPoolExecutor(max_workers=STATE_PARALLEL) as ex:
            results = list(ex.map(one, rows))
        stamp = now if now is not None else time.time()
        for r, (fields, err, state, detail) in zip(rows, results):
            row = dict(r)
            row["backend"] = r["handle"].split(":", 1)[0] if r["handle"] != "-" else "-"
            for k in ("class", "tier", "harness", "provider", "model", "created", "updated"):
                row[k] = fields.get(k, "?")
            row["pr"] = fields.get("pr", "-")
            row["retries"] = fields.get("retries", 0)
            row["read_error"] = err or ""
            row["worker"] = state
            row["worker_detail"] = detail
            row["marker"] = markers.get(r["task"], "none")
            row["lock"] = locks.get(r["task"], "none")
            row["review"] = review_readiness(row["phase"], state, row["marker"], row["pr"])
            upd = parse_time(row["updated"])
            row["age_seconds"] = max(0, int(stamp - upd)) if upd is not None else None
            row["rank"], row["attention"] = attention(row)
            tasks.append(row)
    tasks.sort(key=lambda x: (x["rank"], -(x["age_seconds"] if x["age_seconds"] is not None else 10 ** 12), x["task"]))
    t1 = time.time()
    return {
        "schema": SCHEMA,
        "read_at": int(now if now is not None else t1),
        "took_seconds": round(t1 - t0, 2),
        "ledger_ok": ledger_ok,
        "ledger_error": ledger_error,
        "tasks": tasks,
    }
