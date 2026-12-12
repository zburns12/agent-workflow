"""hq_rex.py — the few Rex operations Lysten HQ needs (LYS-805).

Navigation and layout only. Everything goes through the installed rex CLI
with --autostart=false (HQ never starts, stops or restarts a Rex server) and
names its target by full id. There is no call here that sends input to a
block, closes a block or session that HQ did not just create, or launches an
agent.

Verified against the CLI of server API revision 14 (Linux) and 37 (macOS) on
private servers — see hq/README.md for what still needs the real Rex app.

    focus a worker     rex block ls -s session:<id> --json      (must exist)
                       rex focus -s session:<id> block:<id>     (server side)
                       rex [-C client] do session.select session_id=… window_id=…
    return to HQ       the same select, for the session holding the HQ panes
    HQ layout          rex new / rex split --focus=false / rex block rename
"""

import json
import os
import re
import shutil
import stat
import subprocess

UUID = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
REX_HANDLE_RE = re.compile(r"rex:(%s)/(%s)/([0-9]+)(?:@(unix:///[A-Za-z0-9._/%%~+-]+))?" % (UUID, UUID))
SERVER_RE = re.compile(r"unix:///[A-Za-z0-9._/%~+-]+")
SESSION_ID_RE = re.compile(r"session:%s" % UUID)
BLOCK_ID_RE = re.compile(r"block:%s" % UUID)
WINDOW_ID_RE = re.compile(r"window:%s" % UUID)
CLIENT_RE = re.compile(r"[A-Za-z0-9:._-]{1,80}")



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
    out.append("/Applications/Rex Beta.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex")
    return out


# Block labels are how HQ finds its own panes again — no state file.
L_ORCH, L_MONITOR, L_SHELL = "hq-orchestrator", "hq-monitor", "hq-shell"
HQ_LABELS = (L_ORCH, L_MONITOR, L_SHELL)
HQ_SESSION_LABEL = "lysten-hq"
HQ_WINDOW_LABEL = "Lysten HQ"      # with the session label: set by the one `rex new` that creates HQ

TIMEOUT = "5s"


class RexError(Exception):
    """A Rex step failed. `code` is the exit status hq.sh should use."""

    def __init__(self, msg, code=1):
        Exception.__init__(self, msg)
        self.code = code


def clean(text, limit=200):
    s = "".join(ch if 0x20 <= ord(ch) < 0x7F else "?" for ch in str(text or "")).strip()
    return (s[: limit - 1] + "~") if len(s) > limit else (s or "-")


def resolve_bin():
    """HQ_REX_BIN, else FLEET_REX_BIN, else rex on PATH, else the CLI a Rex app installed
    (the kit's rule, drivers/_contract.sh rex_resolve_bin, plus HQ_REX_BIN in front)."""
    for var in ("HQ_REX_BIN", "FLEET_REX_BIN"):
        v = os.environ.get(var)
        if v:
            if os.path.isfile(v) and os.access(v, os.X_OK):
                return v
            raise RexError("%s=%s is not an executable file" % (var, clean(v)), 2)
    b = shutil.which("rex")
    if b:
        return b
    for b in rex_app_bin_candidates():
        if os.path.isfile(b) and os.access(b, os.X_OK):
            return b
    raise RexError("no rex CLI found (set HQ_REX_BIN or FLEET_REX_BIN)", 2)


def default_server():
    """HQ_REX_SERVER, else FLEET_REX_SERVER; a unix:// socket or nothing (the local server)."""
    v = os.environ.get("HQ_REX_SERVER") or os.environ.get("FLEET_REX_SERVER") or ""
    if v and not SERVER_RE.fullmatch(v):
        raise RexError("the Rex server must be a unix:///absolute/path address; remote hosts are not supported", 2)
    return v


class Rex(object):
    def __init__(self, server=None, binary=None):
        self.bin = binary or resolve_bin()
        self.server = default_server() if server is None else server

    def argv(self, args, client=None):
        a = [self.bin, "--autostart=false", "--timeout", TIMEOUT]
        if self.server:
            a += ["-S", self.server]
        if client:
            a += ["-C", client]
        return a + list(args)

    def run(self, args, client=None):
        """-> (rc, stdout, stderr). The caller's REX_SESSION / REX_BLOCK never pick a target."""
        env = dict(os.environ)
        for k in ("REX_SESSION", "REX_BLOCK", "REX_SERVER", "REX_CLIENT"):
            env.pop(k, None)
        try:
            p = subprocess.run(self.argv(args, client), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, env=env, timeout=20)
        except subprocess.TimeoutExpired:
            return 124, "", "rex did not answer within 20s"
        except OSError as e:
            return 127, "", "cannot run rex: %s" % e
        return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")

    def json(self, args, what):
        rc, out, err = self.run(args)
        if rc != 0:
            raise RexError("%s: rex exit %d: %s" % (what, rc, clean(err)), 3 if rc == 3 else 1)
        try:
            d = json.loads(out)
        except ValueError:
            raise RexError("%s: rex did not print JSON — is %s the Rex terminal's CLI?" % (what, clean(self.bin)))
        if not isinstance(d, dict):
            raise RexError("%s: unexpected JSON from rex" % what)
        return d

    # ── reads ────────────────────────────────────────────────────────────────
    def whoami(self):
        d = self.json(["whoami", "--json"], "whoami")
        if "api_revision" not in d:
            raise RexError("whoami: the answer has no api_revision — is %s the Rex terminal's CLI?" % clean(self.bin))
        return d

    def sessions(self):
        # Strict: an answer that is not the expected inventory RAISES. HQ decides "there is
        # no HQ yet" from these lists, so an incomplete one must never read as an empty one.
        d = self.json(["ls", "--json"], "list sessions")
        if not isinstance(d.get("sessions"), list):
            raise RexError("list sessions: unexpected JSON from rex (no sessions list)")
        out = []
        for s in d["sessions"]:
            sid = s.get("session_id", "") if isinstance(s, dict) else ""
            if not isinstance(sid, str) or not SESSION_ID_RE.fullmatch(sid):
                raise RexError("list sessions: unexpected JSON from rex (an entry without a session id)")
            out.append({"session_id": sid, "label": clean(s.get("label"), 64)})
        return out

    def blocks(self, session_id):
        """Blocks of a session, or None when the session does not exist."""
        rc, out, err = self.run(["block", "ls", "-s", session_id, "--json"])
        if rc == 3:
            return None
        if rc != 0:
            raise RexError("list blocks of %s: rex exit %d: %s" % (session_id, rc, clean(err)))
        try:
            d = json.loads(out)
        except ValueError:
            raise RexError("list blocks of %s: rex did not print JSON" % session_id)
        if not isinstance(d, dict) or not isinstance(d.get("blocks"), list):
            raise RexError("list blocks of %s: unexpected JSON from rex (no blocks list)" % session_id)
        res = []
        for b in d["blocks"]:
            bid = b.get("block_id", "") if isinstance(b, dict) else ""
            if not isinstance(bid, str) or not BLOCK_ID_RE.fullmatch(bid):
                raise RexError("list blocks of %s: unexpected JSON from rex (an entry without a block id)" % session_id)
            w, placement = b.get("window_id", ""), b.get("placement")
            has_window = isinstance(w, str) and WINDOW_ID_RE.fullmatch(w) is not None
            # placement and window decide whether a pane counts as HQ's: they must be there
            if not isinstance(placement, str) or (placement == "placed" and not has_window):
                raise RexError("list blocks of %s: unexpected JSON from rex (an entry without placement or window)" % session_id)
            res.append({"block_id": bid, "label": b.get("label", "") if isinstance(b.get("label"), str) else "",
                        "window_id": w if has_window else "", "placed": placement == "placed"})
        return res

    def window_labels(self, session_id):
        """window_id -> label for a session. A read that fails RAISES: "could not look"
        must never pass for "no HQ window here", or open would make a second session."""
        d = self.json(["window", "ls", "-s", session_id, "--json"], "list windows of %s" % session_id)
        if not isinstance(d.get("windows"), list):
            raise RexError("list windows of %s: unexpected JSON from rex" % session_id)
        res = {}
        for w in d["windows"]:
            wid = w.get("window_id", "") if isinstance(w, dict) else ""
            if not isinstance(wid, str) or not WINDOW_ID_RE.fullmatch(wid):
                raise RexError("list windows of %s: unexpected JSON from rex (an entry without a window id)" % session_id)
            res[wid] = w["label"] if isinstance(w.get("label"), str) else ""     # a window may have no label
        return res

    def app_clients(self):
        rc, out, err = self.run(["client", "ls", "--json"])
        if rc != 0:
            raise RexError("list clients: rex exit %d: %s" % (rc, clean(err)))
        try:
            d = json.loads(out)
        except ValueError:
            raise RexError("list clients: rex did not print JSON")
        res = []
        for c in (d.get("clients") or []) if isinstance(d, dict) else []:
            info = c.get("info") if isinstance(c, dict) else None
            if isinstance(info, dict) and info.get("kind") == "app" and isinstance(c.get("client_id"), str):
                res.append({"client_id": c["client_id"], "label": clean(info.get("label"), 60)})
        return res

    # ── navigation ───────────────────────────────────────────────────────────
    def pick_client(self):
        """The app to ask: HQ_REX_CLIENT, else the only connected app. `none` skips the step."""
        want = os.environ.get("HQ_REX_CLIENT", "")
        if want == "none":
            return None
        if want:
            if not CLIENT_RE.fullmatch(want):
                raise RexError("HQ_REX_CLIENT has characters outside A-Z a-z 0-9 : . _ -", 2)
            return want
        apps = self.app_clients()
        if len(apps) == 1:
            return apps[0]["client_id"]
        if not apps:
            raise RexError("no Rex app is connected to this server, so nothing can be shown. "
                           "Open the Rex app, or set HQ_REX_CLIENT=none to skip the app step.")
        raise RexError("%d Rex apps are connected (%s); set HQ_REX_CLIENT to one of their labels or ids"
                       % (len(apps), ", ".join(a["label"] for a in apps)))

    def show(self, session_id, window_id=None):
        """Ask the app to show a session. Returns a one-line description of what happened."""
        client = self.pick_client()
        if client is None:
            return "app step skipped (HQ_REX_CLIENT=none)"
        args = ["do", "session.select", "session_id=" + session_id]
        if window_id:
            args.append("window_id=" + window_id)
        rc, out, err = self.run(args, client=client)
        if rc != 0:
            raise RexError("the Rex app did not switch (exit %d): %s. If it says Remote Control is off, turn it on in "
                           "the app's settings, or use the app's own session picker (Change Session…)."
                           % (rc, clean(err or out)))
        return "shown in the Rex app"

    def focus_block(self, session_id, block_id):
        rc, out, err = self.run(["focus", "-s", session_id, block_id])
        if rc != 0:
            raise RexError("focus %s: rex exit %d: %s" % (block_id, rc, clean(err)))


def parse_rex_handle(handle):
    """rex:<session>/<block>/<pid>[@unix://sock] -> (session_id, block_id, server) or None."""
    m = REX_HANDLE_RE.fullmatch(handle or "")
    if not m:
        return None
    return "session:" + m.group(1), "block:" + m.group(2), m.group(4) or ""


def describe(went):
    return "%s -> %s %s: %s" % (went["label"], went["session_id"], went["block_id"], went["how"])


def goto_worker(handle, task, app=True, label=None):
    """Focus the EXACT existing session and block of a worker. Never creates anything.

    Returns what was focused: task, session_id, block_id, window_id, how. With
    app=False only the server-side focus is set and the caller (the native Rex
    action, which already runs inside the app) does the session switch itself.
    `label` is what messages call the task (a restricted task's slug is masked).
    """
    name, task = task, (label or task)
    backend = handle.split(":", 1)[0] if handle and handle != "-" else "-"
    if backend == "-":
        raise RexError("%s has no handle in the ledger, so there is no session to go to. Nothing was started." % task)
    if backend != "rex":
        raise RexError("%s runs on the %s backend, which has no Rex session to focus. Nothing was started."
                       % (task, backend), 3)
    parsed = parse_rex_handle(handle)
    if parsed is None:
        raise RexError("%s: the ledger's handle is not a well-formed rex handle. Nothing was started." % task, 2)
    sid, bid, hserver = parsed
    # The handle names its server: a suffix, or none for the machine's default server.
    # HQ_REX_SERVER / FLEET_REX_SERVER never redirect an existing handle (drivers/rex.sh
    # reads it the same way), or status and navigation would look at different servers.
    rex = Rex(server=hserver)
    blocks = rex.blocks(sid)
    if blocks is None:
        raise RexError("%s: its Rex session (%s) no longer exists. Nothing was started." % (task, sid))
    hit = [b for b in blocks if b["block_id"] == bid]
    if not hit:
        raise RexError("%s: its session exists but the worker's block (%s) is gone. Nothing was started." % (task, bid))
    rex.focus_block(sid, bid)
    how = rex.show(sid, hit[0]["window_id"] or None) if app else "pane focused; the app step is the caller's"
    return {"task": name, "label": task, "session_id": sid, "block_id": bid, "window_id": hit[0]["window_id"], "how": how}


def find_hq(rex, half=False):
    """Sessions holding HQ panes: [(session_id, {label: block})]. Found by block label.

    half=True (only `open` asks) also returns a session HQ created but never finished
    labelling: one named lysten-hq whose window carries the HQ window label — both are
    set by the single `rex new` call that creates it, so even when that call's answer
    is lost the session can be found and completed, instead of a second one being made.
    Such an entry is {"_half": first block of that window}. Nothing is ever removed."""
    found = []
    for s in rex.sessions():
        blocks = rex.blocks(s["session_id"]) or []
        mine = {}
        for b in blocks:
            if b["label"] in HQ_LABELS and b["placed"] and b["label"] not in mine:
                mine[b["label"]] = b
        if not mine and half and s["label"] == HQ_SESSION_LABEL:
            wins = rex.window_labels(s["session_id"])
            first = next((b for b in blocks if b["placed"] and wins.get(b["window_id"]) == HQ_WINDOW_LABEL), None)
            if first:
                mine["_half"] = first
        if mine:
            found.append((s["session_id"], mine))
    return found


def the_hq(rex):
    found = find_hq(rex)
    if not found:
        raise RexError("Lysten HQ is not open on this Rex server. Open it with: bin/hq.sh open")
    if len(found) > 1:
        raise RexError("more than one session holds HQ panes (%s). Close the extra panes; nothing was changed."
                       % ", ".join(f[0] for f in found))
    return found[0]


def go_home(app=True, monitor=False, open_kit=None):
    """Show the HQ session. Returns session_id, window_id, monitor_id, how, opened.

    monitor=True also puts the session's focus on the monitor pane (the terminal
    picker). app=False leaves the app step to the caller (the native Rex action).
    open_kit (the kit root; `home --open`) opens HQ first when no session holds an
    HQ pane: the same open_hq as `hq.sh open`, under the same lock, so two presses
    of the key still make one session. An HQ that exists is never touched by it."""
    rex = Rex()
    opened = False
    if open_kit and not find_hq(rex):
        open_hq(open_kit)
        opened = True
    sid, mine = the_hq(rex)
    mon = mine.get(L_MONITOR)
    win = (mon or {}).get("window_id") or next((b["window_id"] for b in mine.values() if b["window_id"]), None)
    if monitor:
        if not mon:
            raise RexError("HQ is open (%s) but its monitor pane is not, so there is no terminal picker to show. "
                           "Run bin/hq.sh open to put it back. Nothing was changed." % sid)
        rex.focus_block(sid, mon["block_id"])
    how = rex.show(sid, win) if app else "the app step is the caller's"
    return {"session_id": sid, "window_id": win or "", "monitor_id": mon["block_id"] if mon else "", "how": how,
            "opened": opened}


PASS_ENV = ("FLEET_TASK_DIR", "FLEET_INBOX", "FLEET_REX_BIN", "FLEET_REX_SERVER", "FLEET_REX_STATE_DIR",
            "FLEET_MOCK_DIR", "HQ_REX_BIN", "HQ_REX_SERVER", "HQ_REX_CLIENT", "HQ_INTERVAL", "HQ_STATE_TIMEOUT",
            "HQ_SHOW_RESTRICTED")


def monitor_argv(kit):
    """The monitor pane's command. A Rex block starts from the login environment, so the
    caller's fleet settings are passed explicitly (names above; values are paths and numbers)."""
    env = ["%s=%s" % (k, os.environ[k]) for k in PASS_ENV if os.environ.get(k)]
    return ["/usr/bin/env"] + env + [os.path.join(kit, "bin", "hq.sh"), "monitor"]


def _split(rex, sid, anchor, direction, ratio, label, cwd, command):
    args = ["split", "-s", sid, "-b", anchor, "--split=" + direction, "--ratio", str(ratio), "--label", label,
            "--focus=false", "-c", cwd, "--json"]
    if command:
        args += ["--"] + command
    d = rex.json(args, "create the %s pane" % label)
    ids = d.get("block_ids") or []
    if not ids or not BLOCK_ID_RE.fullmatch(ids[0]):
        raise RexError("create the %s pane: rex returned no block id" % label)
    return ids[0]


class OpenLock(object):
    """One `open` at a time per user (whatever the server: two spellings of one socket
    address must not get two locks), so two at the same instant cannot each create a
    monitor pane. An flock on an empty file at ONE place per account — the home
    directory from the password database, not $HOME or $TMPDIR, so two callers with
    different environments still meet on the same file: held
    only while `open` runs, released by the kernel if the process dies, and it carries
    no data — the layout is still found by pane labels alone. Waits up to WAIT seconds."""

    WAIT = 30.0

    def __init__(self):
        import pwd
        self.dir = os.path.join(pwd.getpwuid(os.getuid()).pw_dir, ".local", "state", "lysten-hq")
        self.path = os.path.join(self.dir, "open.lock")
        self.fd = None

    def __enter__(self):
        import fcntl
        import time
        try:
            os.makedirs(self.dir, mode=0o700, exist_ok=True)
            fd = os.open(self.path, os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0), 0o600)
        except OSError as e:
            raise RexError("cannot take the HQ open lock %s: %s. Nothing was changed." % (clean(self.path), e))
        st = os.fstat(fd)
        if st.st_uid != os.getuid() or not stat.S_ISREG(st.st_mode):
            os.close(fd)
            raise RexError("the HQ open lock %s is not a file of yours. Nothing was changed." % clean(self.path))
        end = time.time() + self.WAIT
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError:
                if time.time() >= end:
                    os.close(fd)
                    raise RexError("another `hq.sh open` has been running for %ds; nothing was changed. Run it again when it is done."
                                   % self.WAIT)
                time.sleep(0.2)
        self.fd = fd
        return self

    def __exit__(self, *exc):
        if self.fd is not None:
            os.close(self.fd)       # closing releases the flock; the empty file stays, harmlessly


def open_hq(kit, adopt=False):
    with OpenLock():
        return _open_hq(kit, adopt)


def _open_hq(kit, adopt=False):
    """Create what is missing of the HQ layout and nothing else. Returns report lines.

        orchestrator | monitor
                     | shell

    Idempotent: panes are found again by label (hq-monitor, hq-shell,
    hq-orchestrator); an existing pane is never recreated. HQ NEVER launches an
    orchestrator: with --adopt the pane this command runs in is the
    orchestrator (it is left untouched, not even relabelled); without it the
    left pane is a plain shell in orchestrator/ for a human to start one in.
    New panes are created with --focus=false, so focus stays where it was.
    """
    rex = Rex()
    rex.whoami()
    orch_dir = os.path.join(kit, "orchestrator")
    home = os.path.expanduser("~")
    lines = []
    found = find_hq(rex, half=True)
    if len(found) > 1:
        raise RexError("more than one session holds HQ panes (%s). Close the extra panes; nothing was changed."
                       % ", ".join(f[0] for f in found))
    if found:
        sid, mine = found[0]
        if "_half" in mine:
            first = mine.pop("_half")
            rc, _, err = rex.run(["block", "rename", "-s", sid, first["block_id"], L_ORCH])
            if rc != 0:
                raise RexError("label the orchestrator pane of the half-made HQ session %s: rex exit %d: %s. "
                               "Nothing else was changed." % (sid, rc, clean(err)))
            mine[L_ORCH] = first
            lines.append("completing a half-made HQ session: %s" % sid)
        else:
            lines.append("HQ exists: %s" % sid)
    else:
        mine = {}
        if adopt:
            sid, anchor = os.environ.get("REX_SESSION", ""), os.environ.get("REX_BLOCK", "")
            if not BLOCK_ID_RE.fullmatch(anchor) or (sid and not SESSION_ID_RE.fullmatch(sid)):
                raise RexError("--adopt must run inside the orchestrator's Rex pane (REX_BLOCK is not set)", 2)
            if not sid:
                # A Rex pane always has REX_BLOCK; the installed build (0.1.0-preview.25) sets
                # no REX_SESSION. The session is then the one whose block list holds this pane
                # (strict listings: a failed one raises, it never reads as "not there").
                holders = [s["session_id"] for s in rex.sessions()
                           if any(b["block_id"] == anchor for b in (rex.blocks(s["session_id"]) or []))]
                if len(holders) != 1:
                    raise RexError("--adopt: this pane (%s) is not on the Rex server HQ talks to" % anchor)
                sid = holders[0]
            blocks = rex.blocks(sid)
            if blocks is None or not any(b["block_id"] == anchor for b in blocks):
                raise RexError("--adopt: this pane (%s) is not on the Rex server HQ talks to" % anchor)
            lines.append("HQ adopts this session: %s (orchestrator pane %s, untouched)" % (sid, anchor))
            mine["_anchor"] = {"block_id": anchor}
        else:
            # One call creates the session with BOTH marks HQ can find it by again (session
            # label and window label). Whatever fails after this point — a lost answer,
            # missing ids, the pane label — the next open finds that session and completes
            # it (find_hq half=True). Nothing is cleaned up by guessing; nothing is killed.
            again = "Run bin/hq.sh open again: it completes a half-made HQ session instead of making a second one."
            try:
                d = rex.json(["new", HQ_SESSION_LABEL, "-c", orch_dir, "--window", HQ_WINDOW_LABEL, "--json"],
                             "create the HQ session")
            except RexError as e:
                raise RexError("%s. %s" % (e, again), e.code)
            sid = d.get("session_id", "")
            wins = d.get("initial_windows") or [{}]
            first = ((wins[0] if isinstance(wins[0], dict) else {}).get("block_ids") or [""])[0]
            if not SESSION_ID_RE.fullmatch(sid) or not BLOCK_ID_RE.fullmatch(first):
                raise RexError("create the HQ session: rex returned no ids. %s" % again)
            rc, _, err = rex.run(["block", "rename", "-s", sid, first, L_ORCH])
            if rc != 0:
                raise RexError("label the orchestrator pane: rex exit %d: %s. %s" % (rc, clean(err), again))
            mine[L_ORCH] = {"block_id": first}
            lines.append("created HQ session %s — the left pane is a shell in orchestrator/; HQ never starts an orchestrator" % sid)
    # HQ's OWN session carries both marks of its creating call. An adopted session — even one
    # that happens to be named lysten-hq — has no "Lysten HQ" window and is never given a pane
    # in place of its orchestrator.
    standalone = (any(s["session_id"] == sid and s["label"] == HQ_SESSION_LABEL for s in rex.sessions())
                  and HQ_WINDOW_LABEL in rex.window_labels(sid).values())
    if L_MONITOR not in mine:
        if L_SHELL in mine:
            bid = _split(rex, sid, mine[L_SHELL]["block_id"], "above", 62, L_MONITOR, kit, monitor_argv(kit))
        else:
            anchor = (mine.get(L_ORCH) or mine.get("_anchor"))["block_id"]
            bid = _split(rex, sid, anchor, "right", 45, L_MONITOR, kit, monitor_argv(kit))
        mine[L_MONITOR] = {"block_id": bid}
        lines.append("created monitor pane %s" % bid)
    else:
        lines.append("monitor pane exists: %s" % mine[L_MONITOR]["block_id"])
    if L_SHELL not in mine:
        bid = _split(rex, sid, mine[L_MONITOR]["block_id"], "below", 38, L_SHELL, home, None)
        mine[L_SHELL] = {"block_id": bid}
        lines.append("created shell pane %s" % bid)
    else:
        lines.append("shell pane exists: %s" % mine[L_SHELL]["block_id"])
    if L_ORCH not in mine and standalone and "_anchor" not in mine:
        # HQ's own session (not an adopted one, whose orchestrator pane is never labelled):
        # the left pane was closed. Put a plain shell back; HQ still starts no orchestrator.
        bid = _split(rex, sid, mine[L_MONITOR]["block_id"], "left", 55, L_ORCH, orch_dir, None)
        lines.append("created orchestrator shell pane %s (a plain shell; HQ never starts an orchestrator)" % bid)
    lines.append("session: %s" % sid)
    return lines
