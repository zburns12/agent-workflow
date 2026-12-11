"""hq_view.py — the terminal presentation of Lysten HQ (LYS-805).

Presentation only: it takes the snapshot dict from hq_status.py and draws it.
The monitor and the picker are the same table; the monitor redraws it on a
bounded interval and takes single keys. A future native Rex block replaces
this file, not the adapter.

Rows are grouped attention-first:
    NEEDS ATTENTION   blocked, unknown / failed reads, no live worker while the
                      ledger still waits on one, gates-failed, a leftover lock
    REVIEW            in-review, or the worker claims it finished
    WORKING           the backend reports working
    OTHER             everything else that is still open

Three separate columns, never merged: PHASE is the ledger's workflow phase,
WORKER is what the backend reports right now, REVIEW is derived readiness.
"""

import os
import select
import sys
import time

import hq_rex
import hq_status

KEYS = "123456789abcdefghijklmnopstuvwxyz"   # no q (quit), no r (refresh)
GROUPS = ("NEEDS ATTENTION", "REVIEW", "WORKING", "OTHER")
INTERVAL_DEFAULT, INTERVAL_MIN, INTERVAL_MAX = 15, 5, 600


def interval():
    try:
        v = int(os.environ.get("HQ_INTERVAL", INTERVAL_DEFAULT))
    except ValueError:
        v = INTERVAL_DEFAULT
    return min(max(v, INTERVAL_MIN), INTERVAL_MAX)


def fmt_age(seconds):
    if seconds is None:
        return "?"
    if seconds < 90:
        return "%ds" % seconds
    if seconds < 5400:
        return "%dm" % (seconds // 60)
    if seconds < 172800:
        return "%dh" % (seconds // 3600)
    return "%dd" % (seconds // 86400)


def task_label(row):
    """client/slug; a restricted task shows its client and issue only.

    Fail closed: when the record's class could not be read (`?`), the slug is
    hidden too, because the task may be restricted. HQ_SHOW_RESTRICTED=1 shows both.
    """
    if row["task"].startswith("?line-"):
        return "(unreadable line %s)" % row["task"][6:]
    if os.environ.get("HQ_SHOW_RESTRICTED") != "1":
        if row.get("class") == "restricted":
            return "%s/(restricted)" % row["client"]
        if row.get("class", "?") == "?":
            return "%s/(class unread)" % row["client"]
    return row["task"]


def agent_label(row):
    model = row.get("model", "?")
    for prefix in ("claude-", "gpt-"):
        if model.startswith(prefix):
            model = model[len(prefix):]
    return "%s/%s" % (row.get("harness", "?"), model)


def note_for(row, previous):
    """The NOTE column: why the row needs attention, and what was last known."""
    parts = []
    if row.get("stale"):
        parts.append("STALE")
    if row.get("attention") and row["rank"] == 0:
        parts.append(row["attention"])
    if row.get("read_error") and row.get("attention") != "ledger record unreadable":
        parts.append("ledger record unreadable")
    if row.get("worker_detail") and row["worker"] == "unknown" and not row.get("error"):
        parts.append(row["worker_detail"])
    prev = (previous or {}).get(row["task"])
    if row["worker"] == "unknown" and prev:
        parts.append("was %s %s ago" % (prev[0], fmt_age(max(0, int(time.time() - prev[1])))))
    if row.get("retries"):
        parts.append("retries %d" % row["retries"])
    if row.get("lock") == "held":
        parts.append("ledger busy")
    if row.get("delivery") in ("pending", "approved"):
        parts.append("delivery %s" % row["delivery"])
    return "; ".join(parts)


COLUMNS = (   # name, width, drop order (higher goes first when the pane is narrow)
    ("K", 1, 0), ("TASK", 0, 0), ("PHASE", 10, 0), ("WORKER", 11, 0), ("REVIEW", 12, 1),
    ("AGE", 4, 2), ("NOTE", 0, 3), ("ISSUE", 9, 4), ("AGENT", 20, 5),
)

COLOR = {"red": "31", "yellow": "33", "green": "32", "dim": "2", "bold": "1"}


def paint(s, name, on):
    return "\033[%sm%s\033[0m" % (COLOR[name], s) if on and name else s


def worker_color(row):
    w = row["worker"]
    if row["rank"] == 0 and w in ("blocked", "unknown", "dead", "no-handle"):
        return "red"
    if w == "working":
        return "green"
    if w == "done":
        return "yellow"
    return "dim"


def render(snap, width=100, color=False, previous=None, stale_since=None, message="", keys=True, max_rows=None):
    """The whole frame as a list of lines. Returns (lines, keymap) — keymap: key -> row."""
    width = max(1, width)        # the pane's real width: every line below is cut to it, so nothing wraps
    lines, keymap = [], {}
    stamp = time.strftime("%H:%M:%S", time.localtime(snap["read_at"]))
    head = "LYSTEN HQ  fleet monitor   read %s (%.1fs)   read-only" % (stamp, snap.get("took_seconds", 0))
    lines.append(paint(head[:width], "bold", color))
    if stale_since is not None:
        lines.append(paint(("LEDGER READ FAILED — showing the last good read, STALE by %s: %s"
                            % (fmt_age(int(time.time() - stale_since)), snap.get("stale_reason", "")))[:width], "red", color))
    elif not snap.get("ledger_ok", True):
        lines.append(paint(("LEDGER READ FAILED: " + snap.get("ledger_error", ""))[:width], "red", color))
    elif snap.get("ledger_error"):
        lines.append(paint(("note: " + snap["ledger_error"])[:width], "yellow", color))

    rows = snap["tasks"]
    cols = list(COLUMNS)
    notes = {r["task"]: note_for(r, previous) for r in rows}
    task_w = max([len(task_label(r)) for r in rows] + [8])

    tw = min(task_w, 40)
    NOTE_MIN = 18

    def total(cs):
        return sum({"TASK": tw, "NOTE": NOTE_MIN}.get(c[0], c[1]) for c in cs) + 2 * (len(cs) - 1)

    while total(cols) > width and max(c[2] for c in cols) > 0:
        worst = max(c[2] for c in cols)
        cols = [c for c in cols if c[2] != worst]
    names = [c[0] for c in cols]
    if total(cols) > width:        # only the fixed columns are left: TASK gives way, so no line wraps
        tw = max(1, tw - (total(cols) - width))
    note_w = NOTE_MIN + (width - total(cols)) if "NOTE" in names else 0

    def line(cells, colors=None):
        out, plain = [], []
        for n in names:
            w = {"TASK": tw, "NOTE": note_w}.get(n) or dict((c[0], c[1]) for c in COLUMNS)[n]
            text = hq_status.clean(cells.get(n, ""), w) if cells.get(n, "") != "" else ""
            plain.append(text.ljust(w))
            out.append(paint(text.ljust(w), (colors or {}).get(n), color))
        flat = "  ".join(plain).rstrip()
        if len(flat) > width:          # a pane narrower than the fixed columns: plain text, cut
            return flat[:width]
        return "  ".join(out).rstrip()

    if not rows:
        lines.append("")
        lines.append(("no open tasks in the ledger" if snap.get("ledger_ok", True) else "nothing to show")[:width])
    else:
        lines.append(paint(line({n: n for n in names}), "dim", color))
    shown, ki = 0, 0
    for rank, title in enumerate(GROUPS):
        group = [r for r in rows if r["rank"] == rank]
        if not group:
            continue
        lines.append(paint(("%s (%d)" % (title, len(group)))[:width], "red" if rank == 0 else "bold", color))
        for r in group:
            if max_rows is not None and shown >= max_rows:
                continue
            key = ""
            if keys and r["backend"] == "rex" and ki < len(KEYS):
                key = KEYS[ki]
                ki += 1
                keymap[key] = r
            lines.append(line(
                {"K": key, "TASK": task_label(r), "PHASE": r["phase"], "WORKER": r["worker"], "REVIEW": r["review"],
                 "AGE": fmt_age(r["age_seconds"]), "ISSUE": r["issue"], "AGENT": agent_label(r), "NOTE": notes[r["task"]]},
                {"PHASE": "red" if r["phase"] in (hq_status.PHASE_UNKNOWN, hq_status.PHASE_ERROR) else None,
                 "WORKER": worker_color(r), "REVIEW": "yellow" if r["review"] not in ("-", "verifying") else None,
                 "NOTE": "red" if r["rank"] == 0 else "dim", "K": "bold"}))
            shown += 1
    if max_rows is not None and len(rows) > shown:
        lines.append(paint(("… %d more row(s) do not fit this pane" % (len(rows) - shown))[:width], "yellow", color))
    if message:
        lines.append("")
        lines.append(message[:width])
    return lines, keymap


def picker_items(snap):
    """The rows as items for a native list picker (rex.ui.pick), attention-first.

    Same order, labels and masking as the table. `id` is the task name; a row
    that cannot be focused (no Rex session, or an unreadable line) is listed
    too, so nothing is hidden — choosing it reports why, and starts nothing.
    """
    items = []
    for r in snap["tasks"]:
        focusable = r["backend"] == "rex" and not r["task"].startswith("?line-")
        bits = [GROUPS[r["rank"]].lower(), "phase %s" % r["phase"], "worker %s" % r["worker"]]
        if r["review"] != "-":
            bits.append("review %s" % r["review"])
        bits += [r["issue"], agent_label(r), "age %s" % fmt_age(r["age_seconds"])]
        note = note_for(r, None)
        if note:
            bits.append(note)
        if not focusable:
            bits.append("no Rex session to go to")
        items.append({"id": r["task"], "title": hq_status.clean(task_label(r), 80),
                      "subtitle": hq_status.clean(" | ".join(bits), 200),
                      "detail": (r["worker"] if r["rank"] != 0 else "! " + r["worker"])
                                + ("" if focusable else " (no session)"),
                      "icon": "terminal" if focusable else "tag", "focusable": focusable})
    return items


def picker_title(snap):
    counts = [sum(1 for r in snap["tasks"] if r["rank"] == i) for i in range(len(GROUPS))]
    words = ["%d %s" % (n, g) for n, g in zip(counts, ("need attention", "review", "working", "other")) if n]
    return "Lysten HQ: go to a worker (%s)" % (", ".join(words) or "no open tasks")


def term_size():
    try:
        sz = os.get_terminal_size(sys.stdout.fileno())
        if sz.columns < 1 or sz.lines < 1:      # a pty that never got a size reports 0 x 0
            raise ValueError("no size")
        return sz.columns, sz.lines
    except (OSError, ValueError):
        try:
            return max(40, int(os.environ.get("COLUMNS", 100))), 40
        except ValueError:
            return 100, 40


def resolve(task, label):
    """The task's CURRENT ledger line, read now — never a handle remembered from an
    earlier read (the worker may have been replaced, or the task closed, since)."""
    rows, _, err, ok = hq_status.read_ledger_list(hq_status.kit_root())
    hit = [r for r in rows if r["task"] == task and r["named"]]
    if not hit:
        raise hq_rex.RexError("%s is not an open task in the ledger%s. Nothing was started."
                              % (label, " (%s)" % err if err and not ok else ""))
    if hit[0]["handle_bad"]:
        raise hq_rex.RexError("%s: the ledger's handle is not well-formed, so there is no session to go to. "
                              "Nothing was started." % label)
    return hit[0]


def go(row):
    """Focus one worker; returns the message to show. Never raises."""
    try:
        label = hq_status.clean(task_label(row), 80)
        fresh = resolve(row["task"], label)
        return hq_rex.describe(hq_rex.goto_worker(fresh["handle"], fresh["task"], label=label))
    except hq_rex.RexError as e:
        return "ERROR: %s" % e


class RawKeys(object):
    """Single-key input on a tty; a no-op anywhere else."""

    def __init__(self):
        self.fd = sys.stdin.fileno() if sys.stdin.isatty() else None
        self.saved = None

    def __enter__(self):
        if self.fd is not None:
            import termios
            import tty
            self.saved = termios.tcgetattr(self.fd)
            tty.setcbreak(self.fd)
        return self

    def __exit__(self, *exc):
        if self.fd is not None and self.saved is not None:
            import termios
            termios.tcsetattr(self.fd, termios.TCSADRAIN, self.saved)

    def _byte(self, wait):
        if not select.select([self.fd], [], [], wait)[0]:
            return b""
        return os.read(self.fd, 1)

    def _escape(self):
        """Swallow one whole escape sequence (arrows, PageUp = ESC [ 5 ~, ...), parsed by
        its grammar rather than by timing, so a sequence that arrives in pieces is still
        one sequence and none of its bytes is read as a row key.
          ESC [ params... final(0x40-0x7E)    CSI
          ESC O x                             SS3
          ESC x                               Alt-x
        The byte after ESC gets the same 2 s allowance as the rest (the monitor has no use
        for a lone Esc key, so waiting costs nothing): a lone ESC is ignored after that.
        What no terminal program can tell apart is an Esc followed by a deliberate key
        more than 2 s later — then that key is simply a key."""
        b = self._byte(2.0)
        if b == b"[":
            while True:
                b = self._byte(2.0)             # the rest may lag behind on a slow link
                if not b or 0x40 <= b[0] <= 0x7E:
                    return
        if b == b"O":
            self._byte(2.0)

    def drain(self):
        """Drop keys typed before the frame now on screen was drawn: a key means the row it
        was pressed against, and during a slow refresh the rows may have changed places.
        The dropped bytes are read (not flushed blind) and followed with the escape grammar,
        so a sequence cut in two by the redraw is dropped whole: its tail, arriving after
        the frame, is not read as a row key."""
        if self.fd is None:
            return
        state = 0                               # 0 ground, 1 after ESC, 2 inside CSI, 3 after ESC O
        try:
            while select.select([self.fd], [], [], 0)[0]:
                chunk = os.read(self.fd, 1024)
                if not chunk:
                    break
                for c in chunk:
                    if state == 2:
                        state = 0 if 0x40 <= c <= 0x7E else 2
                    elif state == 1:
                        state = 2 if c == 0x5B else 3 if c == 0x4F else 1 if c == 0x1B else 0
                    else:
                        state = 1 if c == 0x1B else 0
            if state == 1:
                self._escape()
            elif state == 2:
                while True:
                    b = self._byte(2.0)
                    if not b or 0x40 <= b[0] <= 0x7E:
                        break
            elif state == 3:
                self._byte(2.0)
        except OSError:
            pass

    def read(self, timeout):
        """One key, or '' when the timeout passes. Without a tty it just waits."""
        if self.fd is None:
            time.sleep(timeout)
            return ""
        r, _, _ = select.select([self.fd], [], [], timeout)
        if not r:
            return ""
        try:
            k = os.read(self.fd, 1).decode("ascii", "replace")
            if k == "\x1b":
                self._escape()
                return ""
            return k
        except OSError:
            return "q"


def with_stale(snap, last_good, stale_since):
    """When the ledger read failed, show the last good read instead, marked STALE.

    Returns (snapshot to draw, last_good, stale_since). Nothing is cached on
    disk: the last good read lives only in the running monitor.
    """
    if snap["ledger_ok"]:
        return snap, snap, None
    if last_good is None:
        return snap, None, None
    shown = dict(last_good)
    shown["tasks"] = [dict(t, stale=True) for t in last_good["tasks"]]
    shown["stale_reason"] = snap["ledger_error"]
    return shown, last_good, stale_since if stale_since is not None else last_good["read_at"]


def fit(snap, width, height, color, previous, stale_since, message):
    """render() with as many rows as the pane is TALL: the frame plus its two footer
    lines never exceeds `height`, so no attention row scrolls away while its key still
    works. Rows that do not fit get no key and are counted in the "... more" line."""
    rows = len(snap["tasks"])
    while True:
        lines, keymap = render(snap, width, color, previous, stale_since, message, max_rows=rows)
        over = len(lines) + 2 - height
        if over <= 0 or rows == 0:
            return lines[:max(1, height - 2)], keymap
        rows = max(0, rows - over)


def monitor(once=False):
    """The live fleet monitor: redraw every HQ_INTERVAL seconds until q."""
    every = interval()
    color = sys.stdout.isatty() and not os.environ.get("NO_COLOR")
    live = sys.stdout.isatty() and not once
    previous = {}          # task -> (last known backend state, when)
    last_good, stale_since, message = None, None, ""
    out = sys.stdout
    if live:
        out.write("\033[?1049h\033[?25l")
    try:
        with RawKeys() as keys:
            while True:
                snap, last_good, stale_since = with_stale(hq_status.snapshot(), last_good, stale_since)
                width, height = term_size()
                foot = "keys: %s go to worker   r refresh   q quit   every %ds" % ("1-9 a-z", every)
                lines, keymap = fit(snap, width, height, color, previous, stale_since, message) if live else \
                    render(snap, width, color, previous, stale_since, message)
                for t in snap["tasks"]:
                    if t["worker"] in hq_status.BACKEND_STATES and not t.get("stale"):
                        previous[t["task"]] = (t["worker"], snap["read_at"])
                if live:
                    out.write("\033[H\033[2J" + "\r\n".join(lines) + "\r\n\r\n" + paint(foot[:width], "dim", color))
                else:
                    out.write("\n".join(lines) + "\n")
                out.flush()
                keys.drain()
                if once:
                    return 0 if snap.get("ledger_ok", True) and stale_since is None else 1
                deadline = time.time() + every
                while True:
                    left = deadline - time.time()
                    if left <= 0:
                        message = ""
                        break
                    k = keys.read(min(left, 1.0))
                    if k in ("q", "\x03", "\x04"):
                        return 0
                    if k == "r":
                        message = ""
                        break
                    if k in keymap:
                        message = go(keymap[k])
                        break
    except KeyboardInterrupt:
        return 0
    finally:
        if live:
            out.write("\033[?25h\033[?1049l")
            out.flush()


def pick():
    """One read, one choice: the picker. Returns the exit status."""
    snap = hq_status.snapshot()
    color = sys.stdout.isatty() and not os.environ.get("NO_COLOR")
    lines, keymap = render(snap, term_size()[0], color)
    sys.stdout.write("\n".join(lines) + "\n\n")
    if not keymap:
        sys.stdout.write("no worker with a Rex session to go to\n")
        return 1
    sys.stdout.write("go to (key, or q): ")
    sys.stdout.flush()
    if sys.stdin.isatty():
        with RawKeys() as keys:
            k = keys.read(300)
    else:
        k = sys.stdin.readline().strip()[:1]
    sys.stdout.write("%s\n" % hq_status.clean(k, 1))
    if k not in keymap:
        sys.stdout.write("nothing chosen\n")
        return 1
    msg = go(keymap[k])
    sys.stdout.write(msg + "\n")
    return 1 if msg.startswith("ERROR") else 0
