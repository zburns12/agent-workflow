#!/usr/bin/env bash
#
# fleet-reconcile.sh — compare what the task ledger records with what exists
# (LYS-793). READ-ONLY: it changes nothing in the ledger, the inbox, any
# worktree or repository, any Rex session, and nothing on GitHub —
# no ledger write, no phase move, no dispatch, prompt, kill, fetch or push, no
# index refresh (git runs with GIT_OPTIONAL_LOCKS=0). The backend state query
# it calls (bin/fleet-ctl.sh state, through the drivers) may create and remove
# its own temp file under $TMPDIR. Run it first
# in a new or restarted orchestrator session, before any other fleet action.
#
#   fleet-reconcile.sh            no arguments
#
# For each OPEN ledger record (bin/fleet-task.sh list / show) it prints ONE
# line of facts, ONE suggested next action and the Linear issue to check:
#
#   task <client/slug> issue=<id> phase=<phase> delivery=<d> owner=<id>
#     worker=<working|blocked|done|dead|none|unknown> worktree=<present|missing|none>
#     ahead=<n|?> dirty=<yes|no|?> remote=<present|absent|unknown>
#     marker=<file[,file]|none> pr=<pr> next=<action> check=<issue>
#   (one line; wrapped here)
#
#   worker   bin/fleet-ctl.sh state <handle>; none = no handle recorded,
#            unknown = fleet-ctl failed or the backend cannot say
#   ahead    commits on the worktree's HEAD not in the recorded base
#   dirty    uncommitted or untracked files outside .agent/ (scratch by design)
#   remote   `git ls-remote --heads origin <branch>`, run in the repo's main
#            checkout; unknown when it fails (offline) or the worktree is gone
#   marker   inbox marker FILE NAMES for the task (never their contents), in
#            ${FLEET_INBOX:-~/code/agent-workflow/orchestrator/inbox}
#   pr       from the host through gh: open#N, draft#N, closed#N,
#            merged#N@<commit>:by=<login>, none, ambiguous (several merged),
#            unknown (gh failed or no GitHub repository is known — never
#            reported as none). Repo: FLEET_GH_REPO, else the record's pr URL,
#            else the main checkout's remote.origin.url. Call:
#              gh pr list --repo <owner/repo> --head <branch> --state all --limit 50
#                --json number,state,isDraft,isCrossRepository,headRefName,mergeCommit,mergedBy
#   next     the FIRST rule that matches (printed with hyphens: close-out,
#            answer-the-worker, open-a-pull-request, client-delivery, ...):
#              recorded worktree missing ...................... investigate
#              pr unknown/ambiguous/closed .................... investigate
#              pr merged, phase in-review ..................... close out
#              pr merged, phase merged, delivery not-required
#                or delivered ................................. close out
#              pr merged, phase merged, delivery otherwise .... client delivery
#              pr merged, any other phase ..................... investigate
#              worker blocked ................................. answer the worker
#              worker working ................................. wait
#              phase verifying ................................ verify
#              phase dispatched / follow-up, worker done or
#                dead, or a marker present .................... verify
#              phase in-review, pr none ....................... open a pull request
#              phase in-review, pr open or draft .............. wait
#              anything else .................................. investigate
#   check    the Linear issue id to check. Reconcile does NOT read Linear (no
#            component has gated Linear access until LYS-791).
#
# Then it lists:
#   missing-worktree: <task> <path>     open record, recorded worktree absent
#   orphan-worktree: <path>             a worktree under the fleet convention
#                                       (FLEET_WORKTREE_ROOTS, colon-separated,
#                                       default ~/code/.worktrees:~/.t3/worktrees;
#                                       {root}/{a}/{b}) with no open record
#   stale-rex-record: <session> ...     a Rex launch record
#                                       (${FLEET_REX_STATE_DIR:-~/.local/state/fleet-rex})
#                                       whose block Rex reports not found
#   rex-record-unknown: <session> ...   liveness could not be shown
#                                       (`rex --autostart=false block ls`)
#
# Every value from a worker, the host or a file is printed as data with
# control and non-ASCII bytes replaced by `?`. Exit 0; 2 when the ledger
# cannot be read (the other lists are still printed).

set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES \
    GIT_COMMON_DIR GIT_NAMESPACE GIT_PREFIX
export GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0

[[ $# -eq 0 ]] || { echo "usage: fleet-reconcile.sh   (no arguments; read-only)" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "error: fleet-reconcile.sh needs python3" >&2; exit 2; }
KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

RC_PY=""
read -r -d '' RC_PY <<'PY' || true
import json, os, re, shutil, subprocess, sys

KIT = sys.argv[1]
HOME = os.environ.get("HOME", "")
FT = os.path.join(KIT, "bin", "fleet-task.sh")
CTL = os.path.join(KIT, "bin", "fleet-ctl.sh")
UUID = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"

def clean(s):
    s = re.sub(r"[^ -~]", "?", str(s))
    return s if s else "-"

def run(cmd, cwd=None, timeout=30, env=None):
    """(rc, stdout, stderr) — never raises; rc None when it could not run."""
    try:
        r = subprocess.run(cmd, cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=timeout, env=env)
        return r.returncode, r.stdout, r.stderr
    except (OSError, subprocess.SubprocessError):
        return None, b"", b""

def git(args, cwd, timeout=30):
    return run(["git", "-c", "core.fsmonitor=false", "-c", "protocol.ext.allow=never",
                "-c", "core.sshCommand=ssh -o BatchMode=yes"] + args, cwd=cwd, timeout=timeout)

# ── ledger ──
def ledger():
    rc, out, err = run([FT, "list"])
    if rc != 0:
        return None, clean((err.decode("utf-8", "replace").strip().splitlines() or ["exit %s" % rc])[0])
    recs = []
    for line in out.decode("ascii", "replace").splitlines():
        if not line or line.startswith("#"):
            continue
        task = line.split("\t", 1)[0]
        rc, sout, serr = run([FT, "show", task])
        if rc != 0:
            return None, "fleet-task.sh show %s exited %s" % (clean(task), rc)
        rec = {}
        for l in sout.decode("ascii", "replace").splitlines():
            if "=" in l and not l.startswith(("lock:", "worker-state:", "task:")):
                k, v = l.split("=", 1)
                if k != "evidence":
                    rec[k] = v
        rec["task"] = task
        recs.append(rec)
    return recs, None

# ── per-task facts ──
def worker_state(handle):
    if handle == "-":
        return "none"
    rc, out, _ = run([CTL, "state", handle], timeout=60)
    w = out.decode("ascii", "replace").strip()
    if rc == 0 and w in ("working", "blocked", "done", "dead"):
        return w
    return "unknown"

def main_checkout(wt):
    rc, out, _ = git(["rev-parse", "--path-format=absolute", "--git-common-dir"], wt)
    if rc != 0:
        return None
    common = out.decode("utf-8", "replace").strip()
    if os.path.basename(common) == ".git":
        return os.path.dirname(common)
    return common or None

def worktree_facts(rec):
    wt, base, branch = rec.get("worktree", "-"), rec.get("base", "-"), rec.get("branch", "-")
    f = {"worktree": "none", "ahead": "?", "dirty": "?", "remote": "unknown", "main": None}
    if wt == "-":
        return f
    if not os.path.isdir(wt):
        f["worktree"] = "missing"
        return f
    f["worktree"] = "present"
    if base != "-":
        rc, out, _ = git(["rev-list", "--count", base + "..HEAD"], wt)
        if rc == 0 and out.strip().isdigit():
            f["ahead"] = out.decode().strip()
    rc, out, _ = git(["status", "--porcelain=v1", "-z", "--untracked-files=normal", "--no-renames"], wt)
    if rc == 0:
        paths = [e[3:] for e in out.decode("utf-8", "replace").split("\0") if len(e) > 3]
        f["dirty"] = "yes" if [p for p in paths if p != ".agent/" and not p.startswith(".agent/")] else "no"
    main = main_checkout(wt)
    f["main"] = main
    if main and branch != "-":
        rc, out, _ = git(["ls-remote", "--heads", "origin", "refs/heads/" + branch], main, timeout=20)
        if rc == 0:
            f["remote"] = "present" if out.strip() else "absent"
    return f

def markers(rec):
    inbox = os.environ.get("FLEET_INBOX", "") or os.path.join(HOME, "code", "agent-workflow", "orchestrator", "inbox")
    prefix = rec["task"].replace("/", "--") + "."
    try:
        names = sorted(n for n in os.listdir(inbox) if n.startswith(prefix))
    except OSError:
        return "none"
    return ",".join(clean(n) for n in names) or "none"

GH_RE = re.compile(r"(?:git@github\.com:|ssh://git@github\.com/|https://github\.com/)([A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100}?)(?:\.git)?")
REPO_RE = re.compile(r"[A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100}")

def gh_repo(rec, main):
    r = os.environ.get("FLEET_GH_REPO", "")
    if r:
        return r if REPO_RE.fullmatch(r) else None
    m = re.fullmatch(r"https://github\.com/([A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100})/pull/[0-9]+", rec.get("pr", "-"))
    if m:
        return m.group(1)
    if main:
        rc, out, _ = git(["config", "--get", "remote.origin.url"], main)
        m = GH_RE.fullmatch(out.decode("utf-8", "replace").strip()) if rc == 0 else None
        if m:
            return m.group(1)
    return None

def pr_state(rec, main):
    branch = rec.get("branch", "-")
    repo = gh_repo(rec, main)
    if repo is None or branch == "-":
        return "unknown"
    gh = os.environ.get("FLEET_GH_BIN", "") or shutil.which("gh") or "gh"
    rc, out, _ = run([gh, "pr", "list", "--repo", repo, "--head", branch, "--state", "all", "--limit", "50",
                      "--json", "number,state,isDraft,isCrossRepository,headRefName,mergeCommit,mergedBy"], timeout=60)
    if rc != 0:
        return "unknown"
    try:
        prs = json.loads(out.decode("utf-8"))
        assert isinstance(prs, list)
    except (ValueError, AssertionError):
        return "unknown"
    mine = [p for p in prs if isinstance(p, dict) and p.get("headRefName") == branch and p.get("isCrossRepository") is False]
    def num(p):
        n = p.get("number")
        return n if isinstance(n, int) and n > 0 else 0
    merged = [p for p in mine if p.get("state") == "MERGED"]
    if len(merged) > 1:
        return "ambiguous"
    if merged:
        p = merged[0]
        oid = (p.get("mergeCommit") or {}).get("oid", "") if isinstance(p.get("mergeCommit"), dict) else ""
        by = (p.get("mergedBy") or {}).get("login", "") if isinstance(p.get("mergedBy"), dict) else ""
        oid = oid[:12] if isinstance(oid, str) and re.fullmatch(r"[0-9a-f]{40}", oid) else "?"
        by = by if isinstance(by, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]{0,38}", by) else "?"
        return "merged#%d@%s:by=%s" % (num(p), oid, by)
    for st in ("OPEN", "CLOSED"):
        c = sorted([p for p in mine if p.get("state") == st], key=num, reverse=True)
        if c:
            if st == "OPEN":
                return "%s#%d" % ("draft" if c[0].get("isDraft") else "open", num(c[0]))
            return "closed#%d" % num(c[0])
    return "none"

def next_action(rec, w, f, mk, pr):
    phase, delivery = rec.get("phase"), rec.get("delivery")
    kind = pr.split("#", 1)[0]
    if f["worktree"] == "missing":
        return "investigate"
    if kind in ("unknown", "ambiguous", "closed"):
        return "investigate"
    if kind == "merged":
        if phase == "in-review":
            return "close out"
        if phase == "merged":
            return "close out" if delivery in ("not-required", "delivered") else "client delivery"
        return "investigate"
    if w == "blocked":
        return "answer the worker"
    if w == "working":
        return "wait"
    if phase == "verifying":
        return "verify"
    if phase in ("dispatched", "follow-up") and (w in ("done", "dead") or mk != "none"):
        return "verify"
    if phase == "in-review":
        return "open a pull request" if kind == "none" else "wait"
    return "investigate"

# ── fleet-convention worktrees and Rex launch records ──
def convention_worktrees():
    roots = os.environ.get("FLEET_WORKTREE_ROOTS", "")
    roots = roots.split(":") if roots else [os.path.join(HOME, "code", ".worktrees"), os.path.join(HOME, ".t3", "worktrees")]
    out = []
    for root in roots:
        if not root or not os.path.isdir(root):
            continue
        for a in sorted(os.listdir(root)):
            pa = os.path.join(root, a)
            if a.startswith(".") or os.path.islink(pa) or not os.path.isdir(pa):
                continue
            for b in sorted(os.listdir(pa)):
                pb = os.path.join(pa, b)
                if not os.path.islink(pb) and os.path.isdir(pb) and os.path.lexists(os.path.join(pb, ".git")):
                    out.append(pb)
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

def rex_records():
    d = os.environ.get("FLEET_REX_STATE_DIR", "") or os.path.join(HOME, ".local", "state", "fleet-rex")
    stale, unknown = [], []
    try:
        names = sorted(n for n in os.listdir(d) if re.fullmatch(UUID, n))
    except OSError:
        return stale, unknown
    b = rex_bin()
    env = {k: v for k, v in os.environ.items() if k not in ("REX_SERVER", "REX_SESSION", "REX_BLOCK", "REX_CLIENT")}
    for sid in names:
        p = os.path.join(d, sid)
        try:
            with open(p, "rb") as fh:
                data = fh.read(65536).decode("ascii", "replace")
        except OSError:
            unknown.append("%s (record unreadable)" % sid)
            continue
        kv = dict(l.split("=", 1) for l in data.splitlines() if "=" in l)
        bid, srv, wt = kv.get("block", ""), kv.get("server", ""), kv.get("worktree", "-")
        desc = "%s block %s server %s worktree %s" % (sid, clean(bid), clean(srv), clean(wt))
        if not re.fullmatch(UUID, bid) or not (srv == "local" or re.fullmatch(r"unix:///[A-Za-z0-9._/%~+-]+", srv)):
            unknown.append("%s (record names no valid block/server)" % desc)
            continue
        if b is None:
            unknown.append("%s (no usable rex CLI)" % desc)
            continue
        cmd = [b, "--autostart=false"] + (["-S", srv] if srv != "local" else []) + ["block", "ls", "-s", "block:" + bid, "--json"]
        rc, out, err = run(cmd, env=env, timeout=15)
        e = (err.decode("utf-8", "replace").strip().splitlines() or [""])[0]
        if rc == 3 and "not found" in e:
            stale.append("%s (rex: not found)" % desc)
        elif rc == 0:
            try:
                ids = [x.get("block_id") for x in (json.loads(out.decode("utf-8")).get("blocks") or []) if isinstance(x, dict)]
            except (ValueError, AttributeError):
                ids = []
            if "block:" + bid not in ids:
                unknown.append("%s (rex answered without listing the block)" % desc)
        else:
            unknown.append("%s (rex exited %s: %s)" % (desc, rc, clean(e[:150])))
    return stale, unknown

def main():
    recs, why = ledger()
    code = 0
    open_wts = set()
    if recs is None:
        print("reconcile: the task ledger could not be read: %s" % why)
        code = 2
        recs = []
    print("reconcile: read-only — changes nothing in the ledger, the inbox, any worktree or repository, any Rex session, or on GitHub "
          "(the backend state query may create and remove its own temp file under $TMPDIR) — %d open ledger record(s). "
          "Linear is NOT read: check= names the issue to look at." % len(recs))
    missing = []
    for rec in recs:
        w = worker_state(rec.get("handle", "-"))
        f = worktree_facts(rec)
        mk = markers(rec)
        pr = pr_state(rec, f["main"])
        nxt = next_action(rec, w, f, mk, pr)
        if rec.get("worktree", "-") != "-":
            open_wts.add(os.path.realpath(rec["worktree"]))
        if f["worktree"] == "missing":
            missing.append("missing-worktree: %s %s" % (clean(rec["task"]), clean(rec["worktree"])))
        print("task %s issue=%s phase=%s delivery=%s owner=%s worker=%s worktree=%s ahead=%s dirty=%s remote=%s marker=%s pr=%s next=%s check=%s" % (
            clean(rec["task"]), clean(rec.get("issue")), clean(rec.get("phase")), clean(rec.get("delivery")),
            clean(rec.get("owner")), w, f["worktree"], f["ahead"], f["dirty"], f["remote"], mk, pr,
            nxt.replace(" ", "-"), clean(rec.get("issue"))))
    for m in missing:
        print(m)
    if code == 0:
        for wt in convention_worktrees():
            if os.path.realpath(wt) not in open_wts:
                print("orphan-worktree: %s (no open ledger record)" % clean(wt))
    stale, unknown = rex_records()
    for s in stale:
        print("stale-rex-record: %s" % s)
    for u in unknown:
        print("rex-record-unknown: %s" % u)
    return code

sys.exit(main())
PY

exec python3 -I -c "$RC_PY" "$KIT_ROOT"
