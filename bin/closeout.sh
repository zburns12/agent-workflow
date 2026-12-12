#!/usr/bin/env bash
#
# closeout.sh — tear down a task's worktree and branch, ONLY on merge evidence
# read from the repository host (LYS-793).
#
# Usage:
#   closeout.sh <repo_root> <client-slug> <task-slug> [--accept-repo-config] [--owner <id>]
#   closeout.sh <repo_root> <client-slug> <task-slug> --discard [--accept-repo-config] [--owner <id>]
#   (--force is gone: it is refused with a pointer to --discard)
#
# Normal close-out (no --discard):
#   1. Asks the host, with `gh` (explicit repo, --json, parsed as data):
#        gh repo view <owner/repo> --json defaultBranchRef
#        gh pr list --repo <owner/repo> --head agent/{client}-{slug} --state all
#            --limit 50 --json number,state,isDraft,isCrossRepository,headRefName,
#            headRefOid,baseRefName,mergeCommit,mergedAt,mergedBy,url
#      The repo is FLEET_GH_REPO (owner/name) when set, else parsed from the
#      main checkout's remote.origin.url (github.com only); gh is FLEET_GH_BIN
#      or `gh` on PATH. Exactly one same-repository pull request for the
#      branch must be MERGED into the default branch, else it refuses with
#      one line naming what it found (open, draft, closed-unmerged, none,
#      unknown when gh fails) and removes nothing.
#   2. The merged content must match the local branch tip T: T is an
#      ancestor of (or equal to) the merge commit M (a merge commit), or the
#      pull request's recorded head commit equals T (squash or rebase), and
#      in both cases M is on the default branch (origin/<default> after a
#      fetch of that one branch, below). A local commit the pull request did
#      not contain refuses.
#      The fetch (LYS-816) depends on the repository's owner (the owner/name
#      above, compared literally):
#      - owner `lystening`: fetched AS THE FLEET GITHUB APP, never with a
#        personal credential. One ref, the default branch the host named,
#        from the explicit URL https://github.com/lystening/<repo>.git (never
#        the remote name origin: an ssh origin, a pushurl or an insteadOf rule
#        decides nothing), with `-c credential.helper= -c credential.helper=
#        <this kit>/bin/fleet-gh-token.sh --git-credential`,
#        credential.username=x-access-token, credential.useHttpPath=true,
#        http.proactiveAuth=basic (git asks the helper before the first
#        request, so the App token is sent even where the host would answer
#        anonymously; a git older than 2.46, which lacks it, refuses), and
#        the guard set of bin/fleet-push.sh on every git command: `env -i`,
#        HOME and XDG_CONFIG_HOME /var/empty (checked empty and unwritable),
#        GIT_CONFIG_GLOBAL=/dev/null, GIT_CONFIG_NOSYSTEM=1,
#        GIT_TERMINAL_PROMPT=0, no lazy fetch, core.sshCommand=/usr/bin/false,
#        core.askPass=, core.hooksPath=/dev/null, no fsmonitor, protocol.allow=
#        never with only https allowed, http.proxy=, http.extraHeader=,
#        http.sslVerify=true, no submodule recursion, no tags, no auto gc.
#        The main checkout's config is untrusted (a worker shares it), so the
#        fetch runs in a throwaway bare repository (`git init --bare
#        --template=` in a 0700 `mktemp -d` inside close-out's temp dir) whose
#        objects/info/alternates borrows the main checkout's object store. The
#        objects the fetch added reach the main checkout through
#        `pack-objects --local | index-pack --stdin`, and only
#        refs/remotes/origin/<default> moves (`update-ref --no-deref`; a
#        symbolic refs/remotes/origin/<default>, which could point at a local
#        branch, refuses, checked before the fetch and again just before the
#        update). The repository name is at most 96 characters (the helper's
#        path rule, lystening/<name>.git, allows 100). No URL is ever
#        resolved in the main checkout, so no entry in its config (insteadOf,
#        credential helper, include, proxy, extra header, ssh command) can
#        choose the destination or the credential. The host is only read. The
#        throwaway directory is removed on every exit (success, refusal,
#        error, signal). The token goes only from the helper to git over the
#        credential pipe: never printed, logged, exported or written. One
#        line: `fetch: lystening/<repo> <default> fetched as the App
#        (fleet-gh-token.sh), <commit>`. ANY failure REFUSES (exit 4, nothing
#        removed, the ledger does not move) with one line naming the
#        repository and the reason class: helper missing or not executable,
#        token helper failed, network or authentication failure, ref not
#        found, or local setup failure. No retry with `git fetch origin`, no
#        check against a stale local origin/<default>, no other credential.
#      - any other owner (the kit repo included; the App is not installed
#        there): as before, `git fetch origin` with the checkout's own git
#        config, after one line saying so; when it fails, a `note:` line and
#        the checks run against the local origin/<default>.
#      Test seam: the one line `APP_GIT=/usr/bin/git`, which
#      bin/fleet-selftest.sh rewrites in a COPY of this script to its fake git
#      (that copy's kit holds a stub helper, so no real token exists there).
#      Nothing in the environment or the arguments moves the git binary, the
#      URL or the helper path.
#   3. Prints who merged and when, as the host reports it, and one fixed line
#      on the limit (below). A merging account listed in
#      bin/fleet-agent-identities.txt (compared literally, case-insensitive),
#      or any other bot login (`name[bot]`, `app/name`), is refused.
#   4. Never infers approval from the ledger, a file in the worktree, an
#      inbox marker or a worker's summary: only the host's answer counts.
#
# Both modes, before removing anything:
#   - Owner (FOLLOWUP-1 #1): for a task with a ledger record (open or not),
#     the caller — REX_BLOCK when set, else --owner, as fleet-task.sh derives
#     it — must equal the record's owner=, checked first and explicitly, so a
#     retry that needs no ledger write is refused for a non-owner too.
#   - Worker and worktree (FOLLOWUP-1 #2): a recorded handle must read `dead`
#     from bin/fleet-ctl.sh state (anything else, unknown included, refuses:
#     kill it first). In the worktree, HEAD must be the branch at the checked
#     tip; no commit reachable from its HEAD, per-worktree refs, HEAD reflog
#     or branch reflog may lie outside the default branch and the checked
#     tip; no tracked change and no untracked file outside .agent/. A normal
#     close-out refuses on any (one line, up to ten commits / paths);
#     --discard lists them all with the unmerged commits. Checked before the
#     ledger moves and again immediately before removal.
#   - Repo-config check (LYS-786): reports any file in <common git dir>/hooks
#     changed after the task was created (ledger `created`, else the
#     worktree's creation), and any core.hooksPath, remote.*.pushurl,
#     url.*.insteadOf / pushInsteadOf, core.sshCommand, credential.helper or
#     include / includeIf entry in the main checkout's local (and per-worktree)
#     config, includes followed. Reports, never fixes; refuses unless
#     --accept-repo-config. extensions.worktreeConfig is not a finding.
#   - Ledger (bin/fleet-task.sh, LYS-789), when the task has an open record:
#     normal close-out records `evidence pr <url>` and `evidence merge
#     <commit> <merged-by> <time>` and moves the phase to `merged`; --discard
#     moves it to `abandoned`. The ledger checks the caller is the owner
#     (REX_BLOCK, or --owner; FLEET_ACTOR_KIND must be set) — any ledger
#     refusal stops close-out before anything is removed. No record: one line
#     says no ledger record was updated, and close-out goes on.
#
# Then, as before: the worktree's .agent/ artifacts are archived to
# ~/code/agent-workflow/archive/{client}/{slug}/; the worktree (found through
# `git worktree list`) is removed with --force (every worktree carries
# untracked .agent/ scratch by design); the local branch is deleted only if it
# still points at the commit that was checked (`git update-ref -d <ref> <T>`);
# `git worktree prune`. Afterwards a normal close-out moves the ledger to
# `closed` only when delivery is not-required or delivered; otherwise it stays
# `merged` and says client delivery is still pending (engineering close-out
# never marks client work delivered).
#
# --discard: for work Zach explicitly throws away. Refused for a ledger task
# whose delivery is approved or delivered. Prints every commit on the branch
# that is on neither the default branch nor any remote-tracking branch, THEN
# records `abandoned` (reason: discarded) and removes. No host check, no fetch.
#
# Never merges, never pushes, never deletes a remote branch, never moves a
# Linear issue. Exit codes: 0 done; 2 usage / unusable input; 4 REFUSED (one
# `REFUSED:` line, nothing removed).

set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES \
    GIT_COMMON_DIR GIT_NAMESPACE GIT_PREFIX

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FT="$KIT_ROOT/bin/fleet-task.sh"
IDENTITIES="$KIT_ROOT/bin/fleet-agent-identities.txt"
LIMIT_LINE="limit: the orchestrator session can still reach Zach's own gh login (LYS-796: the App is a convention, not a boundary), so the merging account alone does not prove a human merged."
USAGE="usage: closeout.sh <repo_root> <client-slug> <task-slug> [--discard] [--accept-repo-config] [--owner <id>]"
# The App fetch (owner lystening; see the header). APP_GIT is ONE literal line:
# bin/fleet-selftest.sh rewrites it in a COPY of this script to its fake git
# (the seam; nothing in the environment or the arguments moves it). HELPER is
# this kit's own token helper, never a path from the environment.
APP_GIT=/usr/bin/git
EMPTY_HOME=/var/empty
HELPER="$KIT_ROOT/bin/fleet-gh-token.sh"
# APP_GITC — every git command of the App fetch: an `env -i` environment (no
# GIT_*, proxy, askpass or ssh variable reaches git), HOME and XDG_CONFIG_HOME
# the empty $EMPTY_HOME (no ~/.netrc, no ~/.gitconfig), no global or system
# config, no prompt, no lazy fetch, and command-line overrides no repository
# config can beat: no ssh, askpass, hooks, fsmonitor, pager, submodule
# recursion or credential helper; https the only protocol.
APP_GITC=(/usr/bin/env -i "PATH=/usr/bin:/bin" "HOME=$EMPTY_HOME" "XDG_CONFIG_HOME=$EMPTY_HOME" GIT_TERMINAL_PROMPT=0
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_NO_LAZY_FETCH=1 GIT_OPTIONAL_LOCKS=0 GIT_PAGER=cat
    "$APP_GIT" -c core.sshCommand=/usr/bin/false -c core.askPass= -c core.hooksPath=/dev/null -c core.fsmonitor=false
    -c core.pager=cat -c protocol.allow=never -c protocol.https.allow=always -c credential.helper=
    -c fetch.recurseSubmodules=false -c submodule.recurse=false -c gc.auto=0 -c maintenance.auto=false)

usage() { echo "error: $*" >&2; echo "$USAGE" >&2; exit 2; }
refuse() { echo "REFUSED: $* Nothing was removed." >&2; exit 4; }
# clean TEXT — host or worker text made printable (control bytes -> ?).
clean() { printf '%s' "$1" | LC_ALL=C tr -c '[:print:]' '?'; }
# clean_lines — the same, line by line (stdin to stdout).
clean_lines() { LC_ALL=C tr '\000-\011\013-\037\177-\377' '?'; }

# The two Python helpers, read once as data and run with python3 -I -c.
HOOKS_PY="" HOST_PY=""
# HOOKS_PY COMMON_DIR WORKTREE CREATED_EPOCH — hook files changed after the task started.
read -r -d '' HOOKS_PY <<'PY' || true
import os, re, stat, sys
common, wt, created = sys.argv[1], sys.argv[2], sys.argv[3]
def clean(s):
    return re.sub(r"[^ -~]", "?", s)
since, why = None, ""
if created:
    since, why = int(created), "the task's ledger created time"
elif wt:
    # The worktree's admin dir, from its .git file; its commondir file is written once, at creation.
    try:
        with open(os.path.join(wt, ".git")) as fh:
            g = fh.read(4096).strip()
        if g.startswith("gitdir: "):
            adm = os.path.realpath(g[8:])
            if adm.startswith(os.path.realpath(common) + "/worktrees/"):
                since, why = int(os.lstat(os.path.join(adm, "commondir")).st_mtime), "the worktree's creation"
    except OSError:
        pass
hooks = os.path.join(common, "hooks")
out = []
try:
    hst = os.lstat(hooks)
    if stat.S_ISLNK(hst.st_mode):
        out.append("hooks: %s is a symlink" % clean(hooks))
except FileNotFoundError:
    hst = None
if hst is not None and not stat.S_ISLNK(hst.st_mode):
    for root, dirs, files in os.walk(hooks):
        for f in sorted(dirs + files):
            p = os.path.join(root, f)
            try:
                st = os.lstat(p)
            except OSError:
                continue
            if stat.S_ISDIR(st.st_mode):
                continue
            t = max(st.st_mtime, st.st_ctime)
            if since is None:
                out.append("hooks: %s (the task's start is unknown, so every hook file is reported)" % clean(p))
            elif t >= since + 1:   # created is truncated to the second
                out.append("hooks: %s changed after %s" % (clean(p), why))
print("\n".join(out))
PY
# HOST_PY REPO_JSON PRS_JSON BRANCH OWNER/REPO — the host's answer as validated key=value lines.
read -r -d '' HOST_PY <<'PY' || true
import json, re, sys
repo_f, prs_f, branch, repo = sys.argv[1:5]
def out(**kv):
    for k, v in kv.items():
        print("%s=%s" % (k, v))
    sys.exit(0)
try:
    d = json.load(open(repo_f))["defaultBranchRef"]["name"]
    prs = json.load(open(prs_f))
    if not isinstance(prs, list):
        raise ValueError
except (ValueError, KeyError, TypeError, OSError):
    out(status="unknown", why="gh gave an unreadable answer")
if not isinstance(d, str) or not re.fullmatch(r"[A-Za-z0-9._][A-Za-z0-9._/-]{0,254}", d):
    out(status="unknown", why="gh gave an unusable default branch name")
mine = [p for p in prs if isinstance(p, dict) and p.get("headRefName") == branch and p.get("isCrossRepository") is False]
def num(p):
    n = p.get("number")
    return n if isinstance(n, int) and n > 0 else 0
merged = [p for p in mine if p.get("state") == "MERGED"]
if len(merged) > 1:
    out(status="ambiguous", default=d, why="%d merged pull requests for the branch (%s)" % (
        len(merged), " ".join("#%d" % num(p) for p in merged)))
if not merged:
    opn = sorted([p for p in mine if p.get("state") == "OPEN"], key=num, reverse=True)
    cls = sorted([p for p in mine if p.get("state") == "CLOSED"], key=num, reverse=True)
    if opn:
        out(status="draft" if opn[0].get("isDraft") else "open", number=num(opn[0]), default=d)
    if cls:
        out(status="closed", number=num(cls[0]), default=d)
    out(status="none", default=d)
p = merged[0]
sha = re.compile(r"[0-9a-f]{40}")
mc = (p.get("mergeCommit") or {}).get("oid") if isinstance(p.get("mergeCommit"), dict) else None
by = (p.get("mergedBy") or {}).get("login") if isinstance(p.get("mergedBy"), dict) else None
at, head, base, url = p.get("mergedAt"), p.get("headRefOid"), p.get("baseRefName"), p.get("url")
n = num(p)
bad = []
if not n: bad.append("number")
if not (isinstance(mc, str) and sha.fullmatch(mc)): bad.append("mergeCommit")
if not (isinstance(head, str) and sha.fullmatch(head)): bad.append("headRefOid")
# A user login, or a GitHub App's bot login in either form (`name[bot]`, or
# `app/name` as gh prints some actors); a bot is refused below unless listed.
if not (isinstance(by, str) and re.fullmatch(r"(?:app/)?[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})(?:\[bot\])?", by)): bad.append("mergedBy (not a user or bot login)")
if not (isinstance(at, str) and re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z", at)): bad.append("mergedAt")
if not (isinstance(url, str) and url == "https://github.com/%s/pull/%d" % (repo, n)): bad.append("url")
if not isinstance(base, str): bad.append("baseRefName")
if bad:
    out(status="unknown", number=n, default=d, why="the merged pull request has unusable fields: " + ", ".join(bad))
if base != d:
    out(status="wrong-base", number=n, default=d, why="it was merged into %s, not the default branch %s" % (
        re.sub(r"[^ -~]", "?", base)[:100], d))
out(status="merged", number=n, default=d, merge=mc, head=head, by=by, at=at, url=url)
PY

[[ $# -ge 3 ]] || usage "missing arguments"
REPO_ROOT="$1" CLIENT="$2" SLUG="$3"
shift 3
DISCARD=0 ACCEPT_CONFIG=0 OWNER_ARGS=() OPT_OWNER=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --discard) DISCARD=1 ;;
        --accept-repo-config) ACCEPT_CONFIG=1 ;;
        --force) echo "REFUSED: --force is gone. To throw away unmerged work, pass --discard (it lists the commits it destroys first). Nothing was removed." >&2; exit 4 ;;
        --owner) [[ $# -ge 2 && -n "$2" ]] || usage "--owner needs a value"; OPT_OWNER="$2" OWNER_ARGS=(--owner "$2"); shift ;;
        *) usage "unknown argument '$(clean "$1")'" ;;
    esac
    shift
done
[[ "$CLIENT" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ && "$SLUG" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$ ]] \
    || usage "client '$(clean "$CLIENT")' / slug '$(clean "$SLUG")' must be [A-Za-z0-9][A-Za-z0-9_-]*"
[[ -d "$REPO_ROOT" ]] || usage "repo_root '$(clean "$REPO_ROOT")' is not a directory"
REPO_ROOT="$(cd "$REPO_ROOT" && pwd -P)"
COMMON_DIR="$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    || usage "repo_root $REPO_ROOT is not a git repository"
[[ -n "$COMMON_DIR" && -d "$COMMON_DIR" ]] || usage "no git common dir for $REPO_ROOT"

TASK="${CLIENT}/${SLUG}"
BRANCH="agent/${CLIENT}-${SLUG}"
BRANCH_REF="refs/heads/$BRANCH"
ARCHIVE_DIR="$HOME/code/agent-workflow/archive/${CLIENT}/${SLUG}"

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/closeout.XXXXXX")" || usage "cannot create a temp dir"
[[ -n "$TMPD" && -d "$TMPD" ]] || usage "cannot create a temp dir"
APP_TMP=""
# app_tmp_rm — remove the App fetch's throwaway directory, only while APP_TMP
# still names a directory of that form (mktemp's) inside TMPD.
app_tmp_rm() {
    if [[ -n "$APP_TMP" && "$APP_TMP" == "$TMPD"/app-fetch.* && -d "$APP_TMP" && ! -L "$APP_TMP" ]]; then
        rm -rf -- "${APP_TMP:?}" 2>/dev/null || true
    fi
    APP_TMP=""
}
# cleanup_tmp — the App fetch's throwaway directory (only when it still names a
# directory of that form inside TMPD), then TMPD's own files and TMPD.
cleanup_tmp() {
    app_tmp_rm
    rm -f "${TMPD:?}/show.err" "${TMPD:?}/repo.json" "${TMPD:?}/prs.json" "${TMPD:?}/gq.out" "${TMPD:?}/gq.err" "${TMPD:?}/gq.in"
    rmdir "${TMPD:?}" 2>/dev/null || true
}
trap cleanup_tmp EXIT

# ── ledger record (read only here; written only through fleet-task.sh) ──
REC_PHASE="" REC_DELIVERY="" REC_CREATED="" REC_PR="" REC_BRANCH="" REC_OWNER="" REC_HANDLE="" REC_WORKTREE="" REC_EVIDENCE=()
LEDGER=none
rc=0; SHOW="$("$FT" show "$TASK" 2>"$TMPD/show.err")" || rc=$?
if [[ $rc -eq 0 ]]; then
    while IFS= read -r line; do
        case "$line" in
            phase=*) REC_PHASE="${line#phase=}" ;;
            delivery=*) REC_DELIVERY="${line#delivery=}" ;;
            created=*) REC_CREATED="${line#created=}" ;;
            pr=*) REC_PR="${line#pr=}" ;;
            branch=*) REC_BRANCH="${line#branch=}" ;;
            owner=*) REC_OWNER="${line#owner=}" ;;
            handle=*) REC_HANDLE="${line#handle=}" ;;
            worktree=*) REC_WORKTREE="${line#worktree=}" ;;
            evidence=*) REC_EVIDENCE+=("${line#evidence=}") ;;
        esac
    done <<<"$SHOW"
    case "$REC_PHASE" in
        closed|abandoned) LEDGER=terminal ;;
        dispatched|verifying|follow-up|in-review|merged) LEDGER=open ;;
        *) refuse "$TASK: the ledger record could not be read (phase '$(clean "$REC_PHASE")')." ;;
    esac
    [[ "$REC_BRANCH" == "$BRANCH" ]] \
        || refuse "$TASK: the ledger record names branch $(clean "$REC_BRANCH"), not $BRANCH."
else
    ERR="$(head -1 "$TMPD/show.err")"
    if [[ $rc -eq 4 && "$ERR" == "REFUSED: no ledger record for task $TASK "* ]]; then
        LEDGER=none
    else
        refuse "$TASK: the task ledger could not be read (fleet-task.sh show exited $rc: $(clean "$ERR"))."
    fi
fi
# ── owner check, explicit and first (FOLLOWUP-1 #1) ──
# Every path that can remove something passes here, whether or not a ledger
# write would follow (a retry of a task already at merged writes nothing).
# The caller id is derived as bin/fleet-task.sh derives it: REX_BLOCK when set
# (a different --owner is refused), else --owner. fleet-task.sh has no
# read-only owner check, so this compares with the owner= that `show` printed.
CALLER=""
if [[ -n "${REX_BLOCK:-}" ]]; then
    [[ -z "$OPT_OWNER" || "$OPT_OWNER" == "$REX_BLOCK" ]] \
        || usage "--owner $(clean "$OPT_OWNER") differs from REX_BLOCK $(clean "$REX_BLOCK"): the owner is the Rex block when REX_BLOCK is set"
    CALLER="$REX_BLOCK"
else
    CALLER="$OPT_OWNER"
fi
[[ -z "$CALLER" || "$CALLER" =~ ^[A-Za-z0-9._:@+-]{1,128}$ ]] || usage "caller id '$(clean "$CALLER")' is not a valid owner id"
if [[ $LEDGER != none ]]; then
    if [[ "$REC_OWNER" == - || -z "$REC_OWNER" ]]; then
        refuse "closeout on $TASK: the task has no owner — take it first with: bin/fleet-task.sh own $TASK."
    fi
    if [[ -z "$CALLER" ]]; then
        refuse "no caller identity: REX_BLOCK is not set and no --owner <id> was given."
    fi
    if [[ "$CALLER" != "$REC_OWNER" ]]; then
        refuse "closeout on $TASK: you ($CALLER) are not its owner — the owner is $(clean "$REC_OWNER"). A stale owner is replaced only with: bin/fleet-task.sh takeover $TASK."
    fi
fi

if [[ $DISCARD -eq 1 && $LEDGER == open && ( "$REC_DELIVERY" == approved || "$REC_DELIVERY" == delivered ) ]]; then
    refuse "$TASK: --discard on a task whose client delivery is $REC_DELIVERY."
fi

# ── worktree, from git itself (T3 or cmux path) ──
WTLIST="$(git -C "$REPO_ROOT" worktree list --porcelain)" \
    || refuse "$TASK: git worktree list failed — cannot tell which worktree to check."
WT_PATH="$(awk -v b="branch ${BRANCH_REF}" '/^worktree /{wt=substr($0,10)} $0==b{print wt; exit}' <<<"$WTLIST")"
FALLBACK="$HOME/code/.worktrees/${CLIENT}/${SLUG}"
if [[ -z "$WT_PATH" ]]; then
    # Not on the branch (detached, or another branch checked out): find it by
    # the ledger's recorded path or the convention path, if git lists it, so
    # the worktree checks below see it (FOLLOWUP-1 #2).
    LISTED="$(sed -n 's/^worktree //p' <<<"$WTLIST")"
    for cand in "$REC_WORKTREE" "$FALLBACK"; do
        [[ -n "$cand" && "$cand" != - ]] || continue
        if grep -qxF -- "$cand" <<<"$LISTED"; then WT_PATH="$cand"; break; fi
    done
fi
if [[ -z "$WT_PATH" ]]; then
    if [[ -e "$FALLBACK" ]]; then
        refuse "$TASK: $FALLBACK exists but git does not list it as a worktree on $BRANCH — investigate it by hand."
    fi
fi

BRANCH_TIP=""
if git -C "$REPO_ROOT" show-ref --verify --quiet "$BRANCH_REF"; then
    BRANCH_TIP="$(git -C "$REPO_ROOT" rev-parse --verify "$BRANCH_REF^{commit}")"
fi

# ── repo-config check (both modes) ──
CREATED_EPOCH=""
if [[ -n "$REC_CREATED" ]]; then
    CREATED_EPOCH="$(TZ=UTC date -j -f '%Y-%m-%dT%H:%M:%SZ' "$REC_CREATED" +%s 2>/dev/null \
        || date -u -d "$REC_CREATED" +%s 2>/dev/null || true)"
fi
FINDINGS="$(python3 -I -c "$HOOKS_PY" "$COMMON_DIR" "${WT_PATH:-}" "${CREATED_EPOCH:-}")" || refuse "$TASK: the repo-config check could not run."
git -C "$REPO_ROOT" config --local --includes --name-only --list -z >/dev/null 2>&1 \
    || refuse "$TASK: the repo-config check could not read the local config (git config --local failed)."
# --worktree legitimately fails when extensions.worktreeConfig is off (then it equals --local, read above).
CFG_KEYS="$( { git -C "$REPO_ROOT" config --local --includes --name-only --list -z 2>/dev/null || true
              git -C "$REPO_ROOT" config --worktree --includes --name-only --list -z 2>/dev/null || true; } \
    | python3 -I -c '
import re, sys
keys = sorted(set(k for k in sys.stdin.buffer.read().decode("utf-8", "replace").split("\0") if k))
pat = re.compile(r"(core\.hookspath|remote\..*\.pushurl|url\..*\.(push)?insteadof|core\.sshcommand|credential\.helper|credential\..*\.helper|include\.path|includeif\..*\.path)", re.S | re.I)
for k in keys:
    if pat.fullmatch(k):
        print("config: %s" % re.sub(r"[^ -~]", "?", k))
')" || refuse "$TASK: the repo-config check could not read the local config."
FINDINGS="$(printf '%s\n%s\n' "$FINDINGS" "$CFG_KEYS" | sed '/^$/d')"
if [[ -n "$FINDINGS" ]]; then
    echo "repo-config: the main checkout ($REPO_ROOT) has settings that act on the orchestrator's own git commands (reported, not fixed):"
    while IFS= read -r f; do echo "  $f"; done <<<"$FINDINGS"
    if [[ $ACCEPT_CONFIG -ne 1 ]]; then
        refuse "$TASK: repo-config findings above; inspect them, then re-run with --accept-repo-config to proceed."
    fi
    echo "repo-config: accepted by --accept-repo-config"
fi

ledger() {   # ledger ARGS... — fleet-task.sh as the caller; any failure stops close-out
    local out lrc=0
    out="$("$FT" "$@" ${OWNER_ARGS[@]+"${OWNER_ARGS[@]}"} 2>&1)" || lrc=$?
    [[ -n "$out" ]] && printf '%s\n' "$out"
    return $lrc
}

# gw ARGS — read-only git in the worker's worktree: no fsmonitor, no optional index write.
gw() { GIT_OPTIONAL_LOCKS=0 git -C "$WT_PATH" -c core.fsmonitor=false "$@"; }

# worker_guard — a recorded worker must read dead (FOLLOWUP-1 #2): a running one
# can change the worktree between the checks and the removal. unknown = running.
worker_guard() {
    [[ -n "$REC_HANDLE" && "$REC_HANDLE" != - ]] || return 0
    local st="" wrc=0
    st="$("$KIT_ROOT/bin/fleet-ctl.sh" state "$REC_HANDLE" 2>/dev/null </dev/null)" || wrc=$?
    [[ $wrc -eq 0 ]] || st=unknown
    if [[ "$st" != dead ]]; then
        refuse "$TASK: the worker $(clean "$REC_HANDLE") reads $(clean "${st:-unknown}"), not dead — kill it first with: bin/fleet-ctl.sh kill $(clean "$REC_HANDLE")."
    fi
}

# gq NAME CMD... — run CMD (stdout to $TMPD/gq.out, stderr to $TMPD/gq.err) and
# refuse, naming NAME, unless it exits 0 (FOLLOWUP-2 #1: the guard fails closed).
gq() {
    local name="$1" grc=0
    shift
    "$@" >"$TMPD/gq.out" 2>"$TMPD/gq.err" || grc=$?
    if [[ $grc -ne 0 ]]; then
        refuse "$TASK: the worktree check could not run: $name failed (exit $grc: $(clean "$(head -1 "$TMPD/gq.err")"))."
    fi
}

# wt_guard MODE EXCLUDE... — what the worktree holds, immediately before removal
# (FOLLOWUP-1 #2). MODE normal refuses; discard (and discard-quiet) only lists.
# Sets WT_EXTRA (commits reachable from the worktree's HEAD, its per-worktree
# refs, its HEAD reflog or the branch reflog, and in none of EXCLUDE),
# WT_DIRTY (tracked changes and untracked files outside .agent/, "XY path") and
# WT_IGNORED (ignored entries outside .agent/, collapsed as git reports them;
# information only, never a refusal — FOLLOWUP-2 #2). Every git command here
# has its exit status checked: any failure refuses, in every mode.
WT_EXTRA="" WT_DIRTY="" WT_IGNORED=""
wt_guard() {
    local mode="$1" sym="" head="" c e cands=() okc=() src=() src_rc=0
    shift
    WT_EXTRA="" WT_DIRTY="" WT_IGNORED=""
    [[ -n "$WT_PATH" && -d "$WT_PATH" ]] || return 0
    # symbolic-ref -q: 0 = on a branch, 1 = detached; anything else is a failure.
    gw symbolic-ref -q HEAD >"$TMPD/gq.out" 2>"$TMPD/gq.err" || src_rc=$?
    [[ $src_rc -le 1 ]] || refuse "$TASK: the worktree check could not run: git symbolic-ref HEAD failed (exit $src_rc: $(clean "$(head -1 "$TMPD/gq.err")"))."
    [[ $src_rc -eq 0 ]] && sym="$(cat "$TMPD/gq.out")"
    gq "git rev-parse HEAD" gw rev-parse --verify 'HEAD^{commit}'
    head="$(cat "$TMPD/gq.out")"
    if [[ "$sym" != "$BRANCH_REF" || "$head" != "$BRANCH_TIP" ]]; then
        local what
        what="the worktree's HEAD is $(clean "${sym:-detached}") at ${head:-?}, not $BRANCH at the checked tip ${BRANCH_TIP:--}"
        [[ $mode == normal ]] && refuse "$TASK: $what — investigate it (--discard only if Zach discards the work)."
        [[ $mode == discard ]] && echo "discard: $what (its commits are listed below)"
    fi
    src=("$head")
    [[ -n "$BRANCH_TIP" ]] && src+=("$BRANCH_TIP")
    gq "git for-each-ref (per-worktree refs)" gw for-each-ref --format='%(objectname)' refs/worktree refs/bisect refs/rewritten
    while IFS= read -r c; do src+=("$c"); done < "$TMPD/gq.out"
    gq "git reflog show HEAD" gw reflog show --format=%H HEAD
    while IFS= read -r c; do src+=("$c"); done < "$TMPD/gq.out"
    if [[ -n "$BRANCH_TIP" ]]; then
        gq "git reflog show $BRANCH_REF" gw reflog show --format=%H "$BRANCH_REF"
        while IFS= read -r c; do src+=("$c"); done < "$TMPD/gq.out"
    fi
    for c in "${src[@]}"; do [[ "$c" =~ ^[0-9a-f]{40}$ ]] && cands+=("$c"); done
    # Peel each object to a commit (FOLLOWUP-3 #1: an annotated tag in
    # refs/worktree/* names its commit). rev-parse --verify --quiet exits 1 when
    # the object does not peel to a commit or is gone (gc) — skipped; any other
    # status is a failure and refuses.
    local prc
    for c in ${cands[@]+"${cands[@]}"}; do
        prc=0; git -C "$REPO_ROOT" rev-parse --verify --quiet "$c^{commit}" >"$TMPD/gq.out" 2>"$TMPD/gq.err" || prc=$?
        if [[ $prc -eq 0 ]]; then
            okc+=("$(cat "$TMPD/gq.out")")
        elif [[ $prc -ne 1 ]]; then
            refuse "$TASK: the worktree check could not run: git rev-parse $c^{commit} failed (exit $prc: $(clean "$(head -1 "$TMPD/gq.err")"))."
        fi
    done
    if [[ ${#okc[@]} -gt 0 ]]; then
        gq "git log (the worktree's commits)" git -C "$REPO_ROOT" log --format='%H %s' "${okc[@]}" --not "$@" --
        WT_EXTRA="$(cat "$TMPD/gq.out")"
    fi
    gq "git status" gw status --porcelain=v1 -z --untracked-files=all --no-renames
    while IFS= read -r -d '' e; do
        [[ ${#e} -gt 3 ]] || continue
        case "${e:3}" in .agent/*|.agent) continue ;; esac
        WT_DIRTY+="${e:0:2} $(clean "${e:3}")"$'\n'
    done < "$TMPD/gq.out"
    WT_DIRTY="${WT_DIRTY%$'\n'}"
    gq "git status --ignored" gw status --porcelain=v1 -z --ignored=traditional --untracked-files=normal --no-renames
    while IFS= read -r -d '' e; do
        [[ "${e:0:3}" == '!! ' ]] || continue
        case "${e:3}" in .agent/*|.agent) continue ;; esac
        WT_IGNORED+="$(clean "${e:3}")"$'\n'
    done < "$TMPD/gq.out"
    WT_IGNORED="${WT_IGNORED%$'\n'}"
    if [[ $mode == normal ]]; then
        if [[ -n "$WT_EXTRA" ]]; then
            refuse "$TASK: the worktree holds $(wc -l <<<"$WT_EXTRA" | tr -d ' ') commit(s) in neither the default branch nor the checked tip: $(cut -c1-12 <<<"$WT_EXTRA" | head -10 | tr '\n' ' ')— investigate (--discard only if Zach discards them)."
        fi
        if [[ -n "$WT_DIRTY" ]]; then
            refuse "$TASK: the worktree has uncommitted changes outside .agent/: $(cut -c4- <<<"$WT_DIRTY" | head -10 | tr '\n' ' ')— investigate (--discard only if Zach discards them)."
        fi
    fi
}

# ignored_line — one line naming the ignored entries the removal deletes (information only).
ignored_line() {
    local n=0
    [[ -n "$WT_IGNORED" ]] && n="$(wc -l <<<"$WT_IGNORED" | tr -d ' ')"
    echo "ignored files will be removed: $n entries${WT_IGNORED:+: $(head -10 <<<"$WT_IGNORED" | tr '\n' ' ' | sed 's/ $//')}"
}

# remove_all — archive, remove the worktree, delete the branch only at the checked tip, prune.
remove_all() {
    # Re-checked immediately before removal: the worker, and what the worktree holds.
    worker_guard
    if [[ $DISCARD -eq 1 ]]; then
        if [[ -n "$WT_PATH" && -d "$WT_PATH" ]]; then
            wt_guard discard-quiet "${NOT_REFS[@]}"
            [[ "$WT_EXTRA" == "$LOST" && "$WT_DIRTY" == "$DIRTY" ]] \
                || refuse "$TASK: the worktree changed after its commits and changes were listed — run --discard again."
        fi
    else
        wt_guard normal "refs/remotes/origin/$H_DEFAULT" "$BRANCH_TIP"
        [[ -n "$WT_PATH" && -d "$WT_PATH" ]] && ignored_line
    fi
    if [[ -n "$WT_PATH" && -d "$WT_PATH/.agent" ]]; then
        mkdir -p "$ARCHIVE_DIR"
        cp -R "$WT_PATH/.agent/." "$ARCHIVE_DIR/"
        echo "archived agent artifacts: $ARCHIVE_DIR"
    fi
    if [[ -n "$WT_PATH" && -d "$WT_PATH" ]]; then
        git -C "$REPO_ROOT" worktree remove --force "$WT_PATH"
        echo "removed worktree: $WT_PATH"
    else
        echo "worktree already gone: ${WT_PATH:-none listed for $BRANCH}"
    fi
    if [[ -n "$BRANCH_TIP" ]]; then
        if git -C "$REPO_ROOT" update-ref -d "$BRANCH_REF" "$BRANCH_TIP"; then
            git -C "$REPO_ROOT" config --remove-section "branch.$BRANCH" 2>/dev/null || true
            echo "deleted branch: $BRANCH (was $BRANCH_TIP)"
        else
            echo "warn: branch $BRANCH moved after it was checked — left in place; investigate it" >&2
        fi
    fi
    git -C "$REPO_ROOT" worktree prune
}

# ── --discard ──
if [[ $DISCARD -eq 1 ]]; then
    # symbolic-ref -q: 0 = set, 1 = origin/HEAD not set; anything else is a failure.
    drc=0; DEFAULT_REF="$(git -C "$REPO_ROOT" symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null)" || drc=$?
    [[ $drc -le 1 ]] || refuse "$TASK: the discard listing could not run: git symbolic-ref refs/remotes/origin/HEAD failed (exit $drc)."
    [[ $drc -eq 0 ]] || DEFAULT_REF=""
    NOT_REFS=(--remotes)
    for r in "$DEFAULT_REF" refs/heads/main refs/heads/master; do
        [[ -n "$r" ]] || continue
        # show-ref --verify --quiet: 0 = present, 1 = absent; anything else refuses (FOLLOWUP-3 #2).
        shrc=0; git -C "$REPO_ROOT" show-ref --verify --quiet "$r" || shrc=$?
        if [[ $shrc -eq 0 ]]; then
            NOT_REFS+=("$r")
        elif [[ $shrc -ne 1 ]]; then
            refuse "$TASK: the discard listing could not run: git show-ref --verify $r failed (exit $shrc)."
        fi
    done
    worker_guard
    LOST="" DIRTY=""
    if [[ -n "$WT_PATH" && -d "$WT_PATH" ]]; then
        wt_guard discard "${NOT_REFS[@]}"
        LOST="$WT_EXTRA" DIRTY="$WT_DIRTY"
    elif [[ -n "$BRANCH_TIP" ]]; then
        LOST="$(git -C "$REPO_ROOT" log --format='%H %s' "$BRANCH_TIP" --not "${NOT_REFS[@]}" --)" \
            || refuse "$TASK: the discard listing could not run: git log (the branch's commits) failed."
    fi
    if [[ -n "$BRANCH_TIP" || -n "$LOST" ]]; then
        echo "discard: $BRANCH has $(sed '/^$/d' <<<"$LOST" | wc -l | tr -d ' ') commit(s) on neither the default branch nor any remote branch; they are destroyed:"
        [[ -z "$LOST" ]] || clean_lines <<<"$LOST" | sed 's/^/  /'
    else
        echo "discard: no local branch $BRANCH"
    fi
    if [[ -n "$DIRTY" ]]; then
        echo "discard: uncommitted changes outside .agent/ in the worktree; they are destroyed:"
        while IFS= read -r e; do echo "  uncommitted: ${e:3} (${e:0:2})"; done <<<"$DIRTY"
    fi
    [[ -n "$WT_PATH" && -d "$WT_PATH" ]] && echo "discard: $(ignored_line)"
    if [[ $LEDGER == open ]]; then
        ledger phase "$TASK" abandoned || refuse "$TASK: the ledger refused to record abandoned (above)."
        echo "ledger: $TASK abandoned (reason: discarded)"
    elif [[ $LEDGER == terminal ]]; then
        echo "ledger: the record for $TASK is already $REC_PHASE; not updated"
    else
        echo "ledger: no ledger record for $TASK — no ledger record was updated"
    fi
    remove_all
    if [[ -d "$ARCHIVE_DIR" || -n "$LOST" ]]; then
        mkdir -p "$ARCHIVE_DIR"
        { echo "closeout: discarded $(date -u +%Y-%m-%dT%H:%M:%SZ) branch $BRANCH tip ${BRANCH_TIP:--}"
          [[ -z "$LOST" ]] || clean_lines <<<"$LOST"; } > "$ARCHIVE_DIR/CLOSEOUT-discarded.txt"
    fi
    exit 0
fi

# app_refuse CLASS — the one refusal line of a failed App fetch (exit 4).
app_refuse() {
    refuse "$TASK: the App fetch of ${GH_REPO:-lystening/?} $H_DEFAULT failed ($1); close-out uses no other credential and does not check against a stale origin/$H_DEFAULT."
}
# app_fetch — owner lystening only (see the header). Fetches the one default
# branch the host named from https://github.com/lystening/<repo>.git AS THE
# APP, into a throwaway bare repository whose objects/info/alternates borrows
# the main checkout's object store; then hands the new objects to the main
# checkout (pack-objects --local | index-pack) and moves only
# refs/remotes/origin/<default> (update-ref). No URL is resolved in the main
# checkout, so nothing in its config can choose the destination or the
# credential. Any failure refuses; there is no fallback.
# app_symref_guard — refs/remotes/origin/<default> in the main checkout must not
# be a symbolic ref: update-ref (even with --no-deref, which would replace the
# link) must never move a ref it points at, such as a local branch. Checked
# before the fetch and again immediately before update-ref.
app_symref_guard() {
    local symrc=0
    # symbolic-ref -q: 0 = symbolic, 1 = not symbolic (or absent); anything else fails closed.
    "${APP_GITC[@]}" -C "$REPO_ROOT" symbolic-ref -q "refs/remotes/origin/$H_DEFAULT" </dev/null >/dev/null 2>&1 || symrc=$?
    case $symrc in
        1) return 0 ;;
        0) app_refuse "local setup failure: refs/remotes/origin/$H_DEFAULT is a symbolic ref" ;;
        *) app_refuse "local setup failure: cannot tell whether refs/remotes/origin/$H_DEFAULT is a symbolic ref (git symbolic-ref exited $symrc)" ;;
    esac
}
app_fetch() {
    local name url obj fetch_git errf new cnt pk rc=0 line why ver vre
    name="${GH_REPO#*/}"
    [[ "$name" =~ ^[A-Za-z0-9._-]{1,100}$ && "$name" != . && "$name" != .. ]] || app_refuse "local setup failure: no usable repository name"
    # The helper answers only for a path lystening/<1-100 of [A-Za-z0-9._-]>,
    # and the path carries ".git": a longer name could never authenticate.
    [[ ${#name} -le 96 ]] || app_refuse "local setup failure: the repository name is longer than 96 characters, which the token helper's path rule cannot carry"
    url="https://github.com/lystening/$name.git"
    # git runs the helper through a shell: its path must need no quoting.
    [[ "$HELPER" =~ ^/[A-Za-z0-9/._-]+$ ]] \
        || app_refuse "helper missing or not executable: the kit path $(clean "$HELPER") has characters a git credential helper path cannot carry"
    [[ -f "$HELPER" && -x "$HELPER" ]] || app_refuse "helper missing or not executable: $HELPER"
    [[ -x "$APP_GIT" ]] || app_refuse "local setup failure: $APP_GIT not found"
    [[ -d "$EMPTY_HOME" && ! -L "$EMPTY_HOME" && ! -w "$EMPTY_HOME" ]] \
        || app_refuse "local setup failure: $EMPTY_HOME is not an existing, unwritable directory; git needs it as an empty HOME"
    for line in .netrc _netrc .gitconfig .config; do
        [[ ! -e "$EMPTY_HOME/$line" && ! -L "$EMPTY_HOME/$line" ]] || app_refuse "local setup failure: $EMPTY_HOME holds $line; git needs it as an empty HOME"
    done
    "${APP_GITC[@]}" check-ref-format "refs/heads/$H_DEFAULT" >/dev/null 2>&1 \
        || app_refuse "ref not found: '$(clean "$H_DEFAULT")' is not a usable branch name"
    # http.proactiveAuth (git 2.46+) makes git ask the helper BEFORE the first
    # request, so the fetch carries the App token even where the host would
    # also answer anonymously (a public repository): "as the App" is then true.
    ver="$("${APP_GITC[@]}" version </dev/null 2>/dev/null)" || ver=""
    vre='^git version ([0-9]{1,4})\.([0-9]{1,4})([. ]|$)'
    if [[ "$ver" =~ $vre ]] && (( BASH_REMATCH[1] > 2 || ( BASH_REMATCH[1] == 2 && BASH_REMATCH[2] >= 46 ) )); then :; else
        app_refuse "local setup failure: $APP_GIT is not git 2.46 or later ($(clean "${ver:-no version}")); without http.proactiveAuth the fetch could run unauthenticated"
    fi
    app_symref_guard
    # The main checkout's object store (data only, checked before use).
    obj="$("${APP_GITC[@]}" -C "$REPO_ROOT" rev-parse --path-format=absolute --git-path objects </dev/null 2>/dev/null)" || obj=""
    if [[ "$obj" == /* && "$obj" != *[[:cntrl:]]* ]]; then obj="$(cd "$obj" 2>/dev/null && pwd -P)" || obj=""; else obj=""; fi
    [[ "$obj" == /* && "$obj" != *[[:cntrl:]]* && -d "$obj" ]] || app_refuse "local setup failure: cannot find the main checkout's object store"

    # The throwaway repository: removed by cleanup_tmp on every exit; a signal
    # becomes an exit so the EXIT trap runs.
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    APP_TMP="$(mktemp -d "$TMPD/app-fetch.XXXXXXXX")" || { APP_TMP=""; app_refuse "local setup failure: cannot create a temporary directory"; }
    chmod 700 "$APP_TMP" || app_refuse "local setup failure: cannot make the temporary directory private"
    fetch_git="$APP_TMP/fetch.git" errf="$APP_TMP/fetch.err"
    "${APP_GITC[@]}" init --quiet --bare --template= "$fetch_git" </dev/null >/dev/null 2>&1 \
        || app_refuse "local setup failure: cannot create the temporary fetch repository"
    { mkdir -p -- "$fetch_git/objects/info" && printf '%s\n' "$obj" > "$fetch_git/objects/info/alternates"; } \
        || app_refuse "local setup failure: cannot point the temporary fetch repository at the object store"

    # The fetch: one URL, one refspec, only this kit's helper, no tags.
    "${APP_GITC[@]}" -C "$fetch_git" \
        -c "credential.helper=$HELPER --git-credential" \
        -c credential.username=x-access-token -c credential.useHttpPath=true \
        -c http.proactiveAuth=basic \
        -c http.proxy= -c http.sslVerify=true -c http.extraHeader= \
        fetch --quiet --no-tags --no-recurse-submodules --no-write-fetch-head --no-auto-maintenance \
        "$url" "+refs/heads/$H_DEFAULT:refs/remotes/origin/$H_DEFAULT" </dev/null >/dev/null 2>"$errf" || rc=$?
    if [[ $rc -ne 0 ]]; then
        # git's own message is classified, never printed (it is untrusted text).
        if grep -q "couldn't find remote ref" "$errf" 2>/dev/null; then why="ref not found: no branch $H_DEFAULT on lystening/$name"
        elif grep -qE '^fleet-gh-token: |could not read (Username|Password)' "$errf" 2>/dev/null; then why="token helper failed: fleet-gh-token.sh gave git no credential"
        else why="network or authentication failure: git fetch exited $rc"; fi
        app_refuse "$why"
    fi
    new="$("${APP_GITC[@]}" -C "$fetch_git" rev-parse --verify --quiet "refs/remotes/origin/$H_DEFAULT^{commit}" </dev/null 2>/dev/null)" || new=""
    [[ "$new" =~ ^[0-9a-f]{40}$ ]] || app_refuse "ref not found: the fetch brought no commit for $H_DEFAULT"

    # Hand over only what the fetch added (the throwaway's own objects; none
    # when the main checkout already had them), then move the one ref.
    cnt="$("${APP_GITC[@]}" -C "$fetch_git" count-objects -v </dev/null 2>/dev/null)" || app_refuse "local setup failure: cannot count the fetched objects"
    pk=0
    while IFS= read -r line; do
        case "$line" in
            "count: "*|"in-pack: "*) [[ "${line#*: }" =~ ^[0-9]+$ ]] || app_refuse "local setup failure: cannot count the fetched objects"
                                     pk=$((pk + ${line#*: })) ;;
        esac
    done <<<"$cnt"
    if [[ $pk -gt 0 ]]; then
        printf '%s\n' "$new" | "${APP_GITC[@]}" -C "$fetch_git" pack-objects --revs --local --stdout -q 2>/dev/null \
            | "${APP_GITC[@]}" -C "$REPO_ROOT" index-pack --stdin >/dev/null 2>&1 \
            || app_refuse "local setup failure: the fetched objects could not be added to the main checkout"
    fi
    "${APP_GITC[@]}" -C "$REPO_ROOT" cat-file -e "$new^{commit}" </dev/null >/dev/null 2>&1 \
        || app_refuse "local setup failure: the fetched commit $new is not readable in the main checkout"
    app_symref_guard
    "${APP_GITC[@]}" -C "$REPO_ROOT" update-ref --no-deref -m "closeout: fetched $GH_REPO $H_DEFAULT as the App" \
        "refs/remotes/origin/$H_DEFAULT" "$new" </dev/null >/dev/null 2>&1 \
        || app_refuse "local setup failure: cannot update refs/remotes/origin/$H_DEFAULT in the main checkout"
    app_tmp_rm
    echo "fetch: $GH_REPO $H_DEFAULT fetched as the App (fleet-gh-token.sh), $new"
}

# ── host evidence (normal close-out) ──
GH="${FLEET_GH_BIN:-gh}"
GH_REPO="${FLEET_GH_REPO:-}"
if [[ -z "$GH_REPO" ]]; then
    ORIGIN_URL="$(git -C "$REPO_ROOT" config --get remote.origin.url 2>/dev/null || true)"
    if [[ "$ORIGIN_URL" =~ ^(git@github\.com:|ssh://git@github\.com/|https://github\.com/)([A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100})$ ]]; then
        GH_REPO="${BASH_REMATCH[2]%.git}"
    else
        refuse "$TASK: cannot name the GitHub repository (remote.origin.url '$(clean "$ORIGIN_URL")' is not github.com; set FLEET_GH_REPO=owner/name)."
    fi
fi
[[ "$GH_REPO" =~ ^[A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100}$ ]] || refuse "$TASK: FLEET_GH_REPO '$(clean "$GH_REPO")' is not owner/name."
if [[ -n "$REC_PR" && "$REC_PR" != - && "$REC_PR" != "https://github.com/$GH_REPO/pull/"* ]]; then
    refuse "$TASK: the ledger's pull request $(clean "$REC_PR") is not in $GH_REPO — investigate remote.origin.url."
fi

rc=0; "$GH" repo view "$GH_REPO" --json defaultBranchRef >"$TMPD/repo.json" 2>/dev/null </dev/null || rc=$?
[[ $rc -eq 0 ]] || refuse "$TASK: pull request state unknown — gh repo view $GH_REPO failed (exit $rc)."
rc=0; "$GH" pr list --repo "$GH_REPO" --head "$BRANCH" --state all --limit 50 \
    --json number,state,isDraft,isCrossRepository,headRefName,headRefOid,baseRefName,mergeCommit,mergedAt,mergedBy,url \
    >"$TMPD/prs.json" 2>/dev/null </dev/null || rc=$?
[[ $rc -eq 0 ]] || refuse "$TASK: pull request state unknown — gh pr list --repo $GH_REPO failed (exit $rc)."

HOST="$(python3 -I -c "$HOST_PY" "$TMPD/repo.json" "$TMPD/prs.json" "$BRANCH" "$GH_REPO")" || refuse "$TASK: the host's answer could not be parsed."
H_STATUS="" H_NUMBER="" H_DEFAULT="" H_MERGE="" H_HEAD="" H_BY="" H_AT="" H_URL="" H_WHY=""
while IFS= read -r line; do
    case "$line" in
        status=*) H_STATUS="${line#status=}" ;;  number=*) H_NUMBER="${line#number=}" ;;
        default=*) H_DEFAULT="${line#default=}" ;; merge=*) H_MERGE="${line#merge=}" ;;
        head=*) H_HEAD="${line#head=}" ;;        by=*) H_BY="${line#by=}" ;;
        at=*) H_AT="${line#at=}" ;;              url=*) H_URL="${line#url=}" ;;
        why=*) H_WHY="${line#why=}" ;;
    esac
done <<<"$HOST"
case "$H_STATUS" in
    merged) ;;
    open|draft) refuse "$TASK: host ($GH_REPO) says pull request #$H_NUMBER for $BRANCH is $H_STATUS, not merged." ;;
    closed) refuse "$TASK: host ($GH_REPO) says pull request #$H_NUMBER for $BRANCH was closed without merging." ;;
    none) refuse "$TASK: host ($GH_REPO) has no pull request for $BRANCH." ;;
    *) refuse "$TASK: host ($GH_REPO) pull request state for $BRANCH is ${H_STATUS:-unknown}${H_NUMBER:+ (#$H_NUMBER)}: ${H_WHY:-no detail}." ;;
esac

echo "host: $GH_REPO pull request #$H_NUMBER ($H_URL) merged by $H_BY at $H_AT, merge commit $H_MERGE into $H_DEFAULT"
echo "$LIMIT_LINE"
if [[ -f "$IDENTITIES" ]]; then
    while IFS= read -r ident || [[ -n "$ident" ]]; do
        ident="${ident%%#*}"; ident="${ident//[[:space:]]/}"
        [[ -z "$ident" ]] && continue
        if [[ "$(tr '[:upper:]' '[:lower:]' <<<"$ident")" == "$(tr '[:upper:]' '[:lower:]' <<<"$H_BY")" ]]; then
            refuse "$TASK: the merging account $H_BY is an agent identity (bin/fleet-agent-identities.txt); an agent merge is not Zach's approval."
        fi
    done < "$IDENTITIES"
fi
# Compared literally above (quoted right-hand side: brackets are not a
# pattern). Any other bot actor is not a human either.
if [[ "$H_BY" == *"[bot]" || "$H_BY" == app/* ]]; then
    refuse "$TASK: the merging account $H_BY is a bot, not a person; a bot merge is not Zach's approval."
fi

# Content: M on the default branch (fetched), and T contained in M or equal to the recorded head.
if [[ "${GH_REPO%%/*}" == lystening ]]; then
    app_fetch
else
    echo "fetch: $GH_REPO is outside lystening: fetching origin $H_DEFAULT with the checkout's own git config"
    if ! git -C "$REPO_ROOT" fetch --quiet --no-tags origin "+refs/heads/$H_DEFAULT:refs/remotes/origin/$H_DEFAULT" </dev/null 2>/dev/null; then
        echo "note: git fetch origin $H_DEFAULT failed; checking against the local origin/$H_DEFAULT"
    fi
fi
git -C "$REPO_ROOT" cat-file -e "$H_MERGE^{commit}" 2>/dev/null \
    || refuse "$TASK: merge commit $H_MERGE is not in the local repository (git fetch origin, then retry)."
git -C "$REPO_ROOT" merge-base --is-ancestor "$H_MERGE" "refs/remotes/origin/$H_DEFAULT" 2>/dev/null \
    || refuse "$TASK: merge commit $H_MERGE is not on origin/$H_DEFAULT."
if [[ -z "$BRANCH_TIP" ]]; then
    echo "content: no local branch $BRANCH — nothing local to compare"
elif git -C "$REPO_ROOT" merge-base --is-ancestor "$BRANCH_TIP" "$H_MERGE" 2>/dev/null; then
    echo "content: the branch tip $BRANCH_TIP is contained in merge commit $H_MERGE"
elif [[ "$BRANCH_TIP" == "$H_HEAD" ]]; then
    echo "content: the branch tip $BRANCH_TIP is the pull request's recorded head (squash/rebase merge $H_MERGE)"
else
    refuse "$TASK: the local branch tip $BRANCH_TIP is not what pull request #$H_NUMBER merged (recorded head $H_HEAD, merge $H_MERGE): the branch has commits the pull request did not contain — use --discard only if Zach discards them."
fi

# ── the worker and the worktree, before the ledger moves (re-checked before removal) ──
worker_guard
wt_guard normal "refs/remotes/origin/$H_DEFAULT" "$BRANCH_TIP"

# ── ledger: evidence and merged, BEFORE removing anything ──
if [[ $LEDGER == open ]]; then
    if [[ "$REC_PR" != "$H_URL" ]]; then
        ledger evidence "$TASK" pr "$H_URL" || refuse "$TASK: the ledger refused the pull request evidence (above)."
    fi
    HAVE=0
    for e in ${REC_EVIDENCE[@]+"${REC_EVIDENCE[@]}"}; do [[ "$e" == "merge $H_MERGE $H_BY $H_AT" ]] && HAVE=1; done
    if [[ $HAVE -eq 0 ]]; then
        ledger evidence "$TASK" merge "$H_MERGE" "$H_BY" "$H_AT" || refuse "$TASK: the ledger refused the merge evidence (above)."
    fi
    if [[ "$REC_PHASE" != merged ]]; then
        ledger phase "$TASK" merged || refuse "$TASK: the ledger refused phase merged (above)."
    fi
elif [[ $LEDGER == terminal ]]; then
    echo "ledger: the record for $TASK is already $REC_PHASE; not updated"
else
    echo "ledger: no ledger record for $TASK (launched without --issue) — no ledger record was updated"
fi

remove_all

if [[ $LEDGER == open ]]; then
    if [[ "$REC_DELIVERY" == not-required || "$REC_DELIVERY" == delivered ]]; then
        ledger phase "$TASK" closed || { echo "warn: the ledger did not move $TASK to closed (above); it stays merged" >&2; exit 1; }
    else
        echo "ledger: $TASK stays merged — client delivery is still pending (delivery=$REC_DELIVERY); engineering close-out never marks client work delivered"
    fi
fi
