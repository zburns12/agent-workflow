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
#      fetch of that one branch). A local commit the pull request did not
#      contain refuses.
#   3. Prints who merged and when, as the host reports it, and one fixed line
#      on the limit (below). A merging account listed in
#      bin/fleet-agent-identities.txt is refused.
#   4. Never infers approval from the ledger, a file in the worktree, an
#      inbox marker or a worker's summary: only the host's answer counts.
#
# Both modes, before removing anything:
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
# records `abandoned` (reason: discarded) and removes. No host check.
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
LIMIT_LINE="limit: until agents have their own GitHub identity (LYS-796), the orchestrator shares Zach's login, so the merging account alone does not prove a human merged."
USAGE="usage: closeout.sh <repo_root> <client-slug> <task-slug> [--discard] [--accept-repo-config] [--owner <id>]"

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
if not (isinstance(by, str) and re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})", by)): bad.append("mergedBy (not a plain user login)")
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
DISCARD=0 ACCEPT_CONFIG=0 OWNER_ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --discard) DISCARD=1 ;;
        --accept-repo-config) ACCEPT_CONFIG=1 ;;
        --force) echo "REFUSED: --force is gone. To throw away unmerged work, pass --discard (it lists the commits it destroys first). Nothing was removed." >&2; exit 4 ;;
        --owner) [[ $# -ge 2 && -n "$2" ]] || usage "--owner needs a value"; OWNER_ARGS=(--owner "$2"); shift ;;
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
trap 'rm -f "${TMPD:?}/show.err" "${TMPD:?}/repo.json" "${TMPD:?}/prs.json"; rmdir "${TMPD:?}" 2>/dev/null || true' EXIT

# ── ledger record (read only here; written only through fleet-task.sh) ──
REC_PHASE="" REC_DELIVERY="" REC_CREATED="" REC_PR="" REC_BRANCH="" REC_EVIDENCE=()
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
if [[ $DISCARD -eq 1 && $LEDGER == open && ( "$REC_DELIVERY" == approved || "$REC_DELIVERY" == delivered ) ]]; then
    refuse "$TASK: --discard on a task whose client delivery is $REC_DELIVERY."
fi

# ── worktree, from git itself (T3 or cmux path) ──
WT_PATH="$(git -C "$REPO_ROOT" worktree list --porcelain \
    | awk -v b="branch ${BRANCH_REF}" '/^worktree /{wt=substr($0,10)} $0==b{print wt; exit}')"
if [[ -z "$WT_PATH" ]]; then
    FALLBACK="$HOME/code/.worktrees/${CLIENT}/${SLUG}"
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

# remove_all — archive, remove the worktree, delete the branch only at the checked tip, prune.
remove_all() {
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
    DEFAULT_REF="$(git -C "$REPO_ROOT" symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null || true)"
    NOT_REFS=(--remotes)
    for r in "$DEFAULT_REF" refs/heads/main refs/heads/master; do
        [[ -n "$r" ]] && git -C "$REPO_ROOT" show-ref --verify --quiet "$r" && NOT_REFS+=("$r")
    done
    LOST=""
    if [[ -n "$BRANCH_TIP" ]]; then
        LOST="$(git -C "$REPO_ROOT" log --format='%H %s' "$BRANCH_TIP" --not "${NOT_REFS[@]}" --)"
        echo "discard: $BRANCH has $(sed '/^$/d' <<<"$LOST" | wc -l | tr -d ' ') commit(s) on neither the default branch nor any remote branch; they are destroyed:"
        [[ -z "$LOST" ]] || clean_lines <<<"$LOST" | sed 's/^/  /'
    else
        echo "discard: no local branch $BRANCH"
    fi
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

# Content: M on the default branch (fetched), and T contained in M or equal to the recorded head.
if ! git -C "$REPO_ROOT" fetch --quiet --no-tags origin "+refs/heads/$H_DEFAULT:refs/remotes/origin/$H_DEFAULT" </dev/null 2>/dev/null; then
    echo "note: git fetch origin $H_DEFAULT failed; checking against the local origin/$H_DEFAULT"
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
