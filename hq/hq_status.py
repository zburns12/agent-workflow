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

SCHEMA = 2      # 2: rows the adapter cannot fully read are kept (phase unknown / error, `error` set)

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
# What the adapter shows in place of a ledger value it does not recognise. A
# row is never dropped for it: it is kept, ranked NEEDS ATTENTION, and `error`
# says what was unexpected.
#   unknown  the line is well-formed but the phase / delivery word is not in
#            the lists above (the kit grew a value HQ does not know yet)
#   error    the line itself is malformed (field count, task name)
PHASE_UNKNOWN, PHASE_ERROR = "unknown", "error"
WORD_RE = re.compile(r"[A-Za-z0-9_-]{1,24}")

TASK_RE = re.compile(r"([A-Za-z0-9][A-Za-z0-9_-]{0,63})/([A-Za-z0-9][A-Za-z0-9_-]{0,127})")
ISSUE_RE = re.compile(r"[A-Z][A-Z0-9]{0,9}-[1-9][0-9]{0,8}")
HANDLE_RE = re.compile(r"(t3code|cmux|herdr|rex|mock):[!-~]{1,500}")
TIME_RE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")
PR_RE = re.compile(r"https://[A-Za-z0-9._/:@+-]{1,500}")       # the ledger's own shape (fleet-task.sh PR_RE)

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


def _quote(word):
    """An unexpected ledger word, for a message: itself when harmless, else `?`."""
    return word if WORD_RE.fullmatch(word or "") else "?"


def parse_list_line(line, number, seen):
    """One data line of `fleet-task.sh list` -> a row dict. Never drops a line.

    A row that reads cleanly has error "". Anything else is KEPT with `error`
    set, so it shows under NEEDS ATTENTION instead of vanishing:
      - an unrecognised phase or delivery word -> that field is "unknown"
        (the raw word is in `error` when it is a plain word);
      - a bad issue id -> "?"; a bad handle -> no handle, `handle_bad`;
      - a wrong field count or task name -> phase "error"; when even the name
        is unusable the row is named `?line-N` and nothing is asked about it.
    """
    f = line.split("\t")
    m = TASK_RE.fullmatch(f[0])
    problems = []
    named = m is not None and f[0] not in seen
    if m is None:
        problems.append("task name not well-formed")
    elif not named:
        problems.append("task listed twice")
    row = {"task": f[0] if named else "?line-%d" % number,
           "client": m.group(1) if named else "?", "slug": m.group(2) if named else "?",
           "issue": "?", "phase": PHASE_ERROR, "delivery": "unknown", "owner": "-", "handle": "-",
           "named": named, "handle_bad": False}
    if len(f) != 6:
        problems.append("ledger line has %d field(s), expected 6" % len(f))
    else:
        if ISSUE_RE.fullmatch(f[1]):
            row["issue"] = f[1]
        else:
            problems.append("issue id not well-formed")
        if not named:
            pass                                   # phase stays "error": the line cannot be trusted
        elif f[2] in PHASES:
            row["phase"] = f[2]
        else:
            row["phase"] = PHASE_UNKNOWN
            problems.append("unexpected phase '%s'" % _quote(f[2]))
        if f[3] in DELIVERIES:
            row["delivery"] = f[3]
        else:
            problems.append("unexpected delivery '%s'" % _quote(f[3]))
        row["owner"] = clean(f[4], 80)
        if f[5] == "-" or HANDLE_RE.fullmatch(f[5]):
            row["handle"] = f[5]
        else:
            row["handle_bad"] = True
            problems.append("handle not well-formed")
    row["error"] = "; ".join(problems)
    return row


def read_ledger_list(root):
    """`fleet-task.sh list` -> (rows, lock_notes, note, ok).

    rows: dicts with task, client, slug, issue, phase, delivery, owner,
    handle, error — every field validated (see parse_list_line). A line that
    fails validation is still a row, marked; its raw text is never shown. ok
    is False only when the ledger could not be read at all (then note says why).
    """
    rc, out, err = _run([os.path.join(root, "bin", "fleet-task.sh"), "list"], LEDGER_TIMEOUT, want_stderr=True)
    if rc is None:
        return [], {}, "ledger list timed out after %ds" % LEDGER_TIMEOUT, False
    if rc != 0:
        first = (err.strip().splitlines() or ["no message"])[0]
        if os.environ.get("HQ_SHOW_RESTRICTED") != "1":
            # The kit names the damaged record (its path holds client/slug); the task may be restricted.
            first = re.sub(r"\S*/\S*", "(path hidden)", first)
        return [], {}, "ledger list failed (exit %d): %s" % (rc, clean(first, 160)), False
    rows, bad, seen = [], 0, set()
    for line in out.splitlines():
        if not line or line.startswith("#"):
            continue
        row = parse_list_line(line, len(rows) + 1, seen)
        if row["named"]:
            seen.add(row["task"])
        if row["error"]:
            bad += 1
        rows.append(row)
    locks = {}
    for line in err.splitlines():
        m = re.match(r"note: (\S+) lock: (.*)$", line)
        if m and TASK_RE.fullmatch(m.group(1)):
            text = m.group(2)
            locks[m.group(1)] = "leftover" if text.startswith("LEFTOVER") else ("unknown" if text.startswith("UNKNOWN") else "held")
    notes = []
    if bad:
        notes.append("%d ledger line(s) had an unexpected shape; shown under NEEDS ATTENTION" % bad)
    return rows, locks, "; ".join(notes), True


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
    pr = got.get("pr", "?")         # the ledger always writes pr=; a record without the line is unread, not "no PR"
    # "-" is the ledger's "no PR". Anything else that is not a PR reference is `?`:
    # unreadable, which is not the same as absent (and must not show as no-pr).
    f["pr"] = pr if (pr == "-" or PR_RE.fullmatch(pr)) else "?"
    m = re.fullmatch(r"([0-9]{1,3}) \S+", got.get("retry", "-"))
    f["retries"] = int(m.group(1)) if m else 0
    return f, ("pr reference unreadable" if f["pr"] == "?" else None)


def read_worker_state(root, handle, timeout):
    """`fleet-ctl.sh state <handle>` -> (state, detail). Never raises."""
    if handle == "-":
        return "no-handle", "the ledger has no handle for this task"
    rc, out, _ = _run([os.path.join(root, "bin", "fleet-ctl.sh"), "state", handle], timeout, env=driver_env())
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


_DRIVER_ENV = []


def driver_env():
    """The environment of HQ's own `fleet-ctl.sh state` calls.

    drivers/rex.sh finds the Rex CLI by the kit's rule (FLEET_REX_BIN, else
    `rex` on PATH, else the CLI a Rex app installed), which HQ follows too. HQ
    has one setting of its own in front of that rule, HQ_REX_BIN. So that the
    WORKER column is read with the same CLI as everything else HQ does, HQ
    passes the CLI it resolved to its own read-only state queries when
    FLEET_REX_BIN is not set. Nothing is exported and no file is written; an
    explicit FLEET_REX_BIN always wins.
    """
    if not _DRIVER_ENV:
        env = None
        if not os.environ.get("FLEET_REX_BIN"):
            try:
                import hq_rex
                env = dict(os.environ, FLEET_REX_BIN=hq_rex.resolve_bin())
            except Exception:           # no Rex CLI at all: the driver reports that itself
                env = None
        _DRIVER_ENV.append(env)
    return _DRIVER_ENV[0]


def marker_name(client, slug):
    return "%s--%s" % (client, slug)


def read_markers(rows, inbox):
    """Completion markers by existence only: task -> finished | gates-failed | ambiguous |
    unreadable | none. Only "no such file" means none: any other failure to look
    (permissions, I/O) is `unreadable`, so a hidden gates-failed marker cannot pass as absent."""
    names = {}
    rows = [r for r in rows if r.get("named", True)]      # a `?line-N` row has no marker name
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
            except (FileNotFoundError, NotADirectoryError):
                continue
            except OSError:
                found = "unreadable"
                break
            if stat.S_ISREG(st.st_mode):
                found = word
                break
        if found not in ("none", "unreadable") and len(names[base.lower()]) > 1:
            found = "ambiguous"
        res[r["task"]] = found
    return res


def review_readiness(phase, worker, marker, pr):
    """One word on where the task stands for REVIEW — derived, never stored.

    unknown       in-review, but the PR reference could not be read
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
        if pr == "?":
            return "unknown"            # the PR reference could not be read: neither ready nor no-pr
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
    if row.get("error"):
        return 0, row["error"]
    if row.get("read_error"):
        return 0, "ledger record unreadable"
    if w == "blocked":
        return 0, "worker is blocked"
    if w == "unknown":
        return 0, "worker state unknown"
    if w in ("dead", "no-handle") and phase in WAITING_ON_WORKER:
        return 0, "no live worker" if w == "dead" else "no handle recorded"
    if row["marker"] in ("gates-failed", "ambiguous", "unreadable"):
        return 0, {"gates-failed": "gates failed", "ambiguous": "ambiguous marker",
                   "unreadable": "inbox unreadable: completion markers unknown"}[row["marker"]]
    if row.get("lock") in ("leftover", "unknown"):
        return 0, "ledger lock needs a look"
    if row["review"] in ("ready", "no-pr", "claimed", "unknown"):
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
    markers = read_markers(rows, inbox)     # over EVERY row: a marker name shared with a row past the limit is still ambiguous
    if len(rows) > MAX_TASKS:
        # A limit of the DISPLAY only: read_ledger_list (what goto looks a task up in) is never cut.
        ledger_error = "; ".join(x for x in ("showing the first %d of %d open tasks" % (MAX_TASKS, len(rows)), ledger_error) if x)
        rows = rows[:MAX_TASKS]

    def one(r):
        if not r["named"]:                  # nothing can be asked about a line with no usable name
            return {}, "", "unknown", "ledger line unreadable"
        fields, err = read_ledger_show(root, r["task"])
        if r["handle_bad"]:
            return fields, err, "unknown", "handle not well-formed"
        state, detail = read_worker_state(root, r["handle"], state_timeout)
        return fields, err, state, detail

    tasks = []
    if rows:
        with concurrent.futures.ThreadPoolExecutor(max_workers=STATE_PARALLEL) as ex:
            results = list(ex.map(one, rows))
        stamp = now if now is not None else time.time()
        for r, (fields, err, state, detail) in zip(rows, results):
            row = dict(r)
            del row["named"], row["handle_bad"]
            row["backend"] = r["handle"].split(":", 1)[0] if r["handle"] != "-" else "-"
            for k in ("class", "tier", "harness", "provider", "model", "created", "updated"):
                row[k] = fields.get(k, "?")
            row["pr"] = fields.get("pr", "?")        # no record read: unknown, not "no PR"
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
