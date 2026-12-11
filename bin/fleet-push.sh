#!/bin/bash
# Tracing off FIRST (same guard as bin/fleet-gh-token.sh): an inherited
# SHELLOPTS=xtrace, `bash -x`, or a DEBUG trap left by BASH_ENV would otherwise
# print the token.
set +x
trap - DEBUG ERR RETURN EXIT
set +xv
#
# fleet-push.sh — the orchestrator's push and draft pull request AS THE FLEET
# GITHUB APP (`lysten-fleet[bot]`, LYS-796), for `lystening/*` repositories.
# Never for a worker; never for the kit repo (the App is not installed there:
# the dispatch skill's main-checkout push applies).
#
# Usage: fleet-push.sh <repo_root> <branch> [--draft-pr --title <text> --body-file <file>]
#
# Refuses (one line, exit 1; exit 2 for a usage error) unless:
#   - <repo_root> is a repository's main checkout (not a linked worktree, not bare);
#   - <branch> exists locally and is `agent/<client>-<slug>` (lower-case
#     letters, digits, `-`), and is not the repository's default branch (the
#     API's answer and the local origin/HEAD, when present);
#   - origin has exactly one URL, it names github.com and owner `lystening`
#     (https://github.com/lystening/<repo>[.git], git@github.com:lystening/<repo>[.git]
#     or ssh://git@github.com/lystening/<repo>[.git]); any other owner — the
#     kit repo's included — is refused with the manual-push pointer.
#
# The push never runs inside <repo_root>: a worker's linked worktree shares
# that repository's config and hooks and can change them at any moment, so
# they are untrusted. Every git command runs with one guard set (no lazy
# fetch, no ssh command, askpass, hooks, fsmonitor, pager, submodule
# recursion or credential helper from any config; https only), and the
# commit must already be in the local object store: a read never reaches the
# network. From <repo_root> the script only READS data, each value
# checked by pattern before use and nothing from it executed: the origin URL
# (the only source of the repository name), the branch's commit id,
# origin/HEAD and the path of the object store. It then creates a throwaway
# bare repository (`git init --bare --template=` in a 0700 `mktemp -d` under
# $TMPDIR) whose objects/info/alternates borrows the source's object store,
# checks the commit is readable there, and pushes FROM IT, naming the commit
# id itself (`<sha>:refs/heads/<branch>`): the throwaway repository has no
# ref another process could rewrite between the check and the push. Its config is what `git init` wrote: no
# remotes, no hooks, no includes. The source repository's config and hooks
# therefore cannot change who authenticates, where the token goes or what is
# pushed. The throwaway repository is removed on every exit (success,
# refusal, error, signal). LFS: hooks never run, so no LFS objects are
# uploaded; a repository that uses LFS needs the manual push.
#
# The push: `git -C <throwaway> push --porcelain https://github.com/lystening/<repo>.git
# <sha>:refs/heads/<branch>` (explicit one-shot URL and refspec,
# never forced), with `-c credential.helper= -c credential.helper=<this kit>/
# bin/fleet-gh-token.sh --git-credential` for that one command (every other
# helper cleared) and overrides for everything that could change who
# authenticates, where the token goes or what is pushed: --no-verify (no
# hooks) and core.hooksPath=/dev/null, --no-follow-tags and
# push.followTags=false, --no-recurse-submodules, --no-signed, core.askPass=
# (empty), core.sshCommand=/usr/bin/false, credential.username=x-access-token,
# credential.useHttpPath=true (the helper then checks the lystening/ path),
# http.proxy= , http.sslVerify=true, http.extraHeader= (empty resets the
# list), protocol.allow=never with only https allowed. git runs with HOME and
# XDG_CONFIG_HOME set to /var/empty (checked: a directory, not a symlink, not
# writable, no .netrc / _netrc / .gitconfig / .config), so ~/.netrc is not
# read and cannot authenticate the push; every other child gets that HOME too
# and python runs isolated (-I). GIT_TERMINAL_PROMPT=0, global and system git
# config not read (GIT_CONFIG_GLOBAL=/dev/null, GIT_CONFIG_NOSYSTEM=1), an
# `env -i` environment (no GIT_ASKPASS, GIT_SSH*, GIT_CONFIG_*, proxy,
# GIT_SSL_* or GIT_TRACE* variable reaches git), no ssh. git's porcelain
# answer must name exactly the push URL (`To <url>`) and exactly the one
# ref; anything else is refused. The source repository is never changed.
#
# --draft-pr: a draft pull request against the default branch through the
# REST API with curl; the token is a header on curl's stdin, title and body
# are a JSON document built by python (title from the argument, body from the
# file; nothing is interpolated by the shell). An open pull request for the
# branch is reported and nothing is created. Prints the pull request URL.
#
# Output: fixed-format lines (`repo:`, `push:`, `pull request:`). The token
# is never in an argument, an environment, a file, the output or a trace.

# Every variable this script assigns is unset before first use (an inherited
# export of the same name would keep its export attribute).
unset -v TOKEN RESP REPO_ROOT BRANCH DRAFT TITLE BODY_FILE OWNER REPO ORIGIN_URL URLS PUSH_URL DEFAULT LOCAL_DEFAULT \
    GIT_DIR_ABS COMMON_DIR TOP HELPER SELF KIT_ROOT API TOOL_USR GIT CURL PYTHON3 RUN GITRUN OUT PORC FLAG SHA \
    n rc line a PR_URL MAPPED REQ EMPTY_HOME t EXTRA TO OBJ TMPBASE PUSH_TMP PUSH_GIT 2>/dev/null \
    || { echo "fleet-push: a variable this script uses is read-only in the calling environment; refusing" >&2; exit 1; }

set -euo pipefail

# System tools by absolute path; bin/fleet-selftest.sh rewrites this one line
# to its fake tools (the seam, as in bin/fleet-gh-token.sh).
TOOL_USR=/usr/bin
GIT="$TOOL_USR/git" CURL="$TOOL_USR/curl" PYTHON3="$TOOL_USR/python3"

API="https://api.github.com"
SELF="${BASH_SOURCE[0]}"
[[ "$SELF" == */* ]] || SELF="./$SELF"
KIT_ROOT="$(cd "${SELF%/*}/.." && pwd -P)"
HELPER="$KIT_ROOT/bin/fleet-gh-token.sh"

refuse() { echo "fleet-push: $*" >&2; exit 1; }
usage() { echo "fleet-push: $*" >&2; echo "usage: fleet-push.sh <repo_root> <branch> [--draft-pr --title <text> --body-file <file>]" >&2; exit 2; }
# EMPTY_HOME — the HOME (and XDG_CONFIG_HOME) every child gets: an empty
# directory this user cannot write, so libcurl never reads a ~/.netrc (which a
# worker could plant), git no ~/.gitconfig or ~/.config/git, python no user
# site. ONE line, so bin/fleet-selftest.sh can point it elsewhere to test the
# check. (fleet-gh-token.sh resolves the real HOME itself, for `security` only.)
EMPTY_HOME=/var/empty
RUN=(/usr/bin/env -i "PATH=/usr/bin:/bin" "HOME=$EMPTY_HOME")
# GITRUN — git with no global/system config, no prompt, the empty HOME.
# No lazy fetch (a promisor remote would otherwise fetch a missing object, and
# run the repository's ssh command, during a plain read), no optional locks,
# no pager.
GITRUN=(/usr/bin/env -i "PATH=/usr/bin:/bin" "HOME=$EMPTY_HOME" "XDG_CONFIG_HOME=$EMPTY_HOME" GIT_TERMINAL_PROMPT=0 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_NO_LAZY_FETCH=1 GIT_OPTIONAL_LOCKS=0 GIT_PAGER=cat)
# GITC — EVERY git command (source reads, the throwaway repository, the push):
# GITRUN plus one guard set that no repository's config can override, since
# command-line -c wins. The push adds its helper and push-only options.
GITC=("${GITRUN[@]}" "$GIT" -c core.sshCommand=/usr/bin/false -c core.askPass= -c core.hooksPath=/dev/null -c core.fsmonitor=false
    -c core.pager=cat -c protocol.allow=never -c protocol.https.allow=always -c credential.helper=
    -c fetch.recurseSubmodules=false -c submodule.recurse=false)
# clean — untrusted text made printable, one line, at most 300 characters.
clean() { printf '%s' "$1" | LC_ALL=C "${RUN[@]}" tr -c '[:print:]' '?' | "${RUN[@]}" cut -c1-300; }

[[ "${1:-}" == -h || "${1:-}" == --help ]] && { "${RUN[@]}" sed -n '/^# fleet-push.sh —/,/^# is never in an argument/p' "$SELF" | "${RUN[@]}" sed 's/^# \{0,1\}//'; exit 0; }
[[ $# -ge 2 ]] || usage "needs <repo_root> and <branch>"
REPO_ROOT="$1" BRANCH="$2"; shift 2
DRAFT=0 TITLE="" BODY_FILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --draft-pr) DRAFT=1; shift ;;
        --title) [[ $# -ge 2 ]] || usage "--title needs a value"; TITLE="$2"; shift 2 ;;
        --body-file) [[ $# -ge 2 ]] || usage "--body-file needs a value"; BODY_FILE="$2"; shift 2 ;;
        *) usage "unknown argument" ;;
    esac
done
if [[ $DRAFT -eq 1 ]]; then
    [[ -n "$TITLE" ]] || usage "--draft-pr needs --title <text>"
    [[ -n "$BODY_FILE" ]] || usage "--draft-pr needs --body-file <file>"
    [[ -f "$BODY_FILE" && -r "$BODY_FILE" ]] || refuse "body file is missing or unreadable"
    [[ ${#TITLE} -le 256 ]] || refuse "the title is longer than 256 characters"
    n="$("${RUN[@]}" wc -c < "$BODY_FILE" | "${RUN[@]}" tr -d ' ')" || n=""
    [[ "$n" =~ ^[0-9]+$ && $n -le 1048576 ]] || refuse "body file is larger than 1 MiB or cannot be measured"
else
    [[ -z "$TITLE" && -z "$BODY_FILE" ]] || usage "--title and --body-file go with --draft-pr"
fi

for t in "$GIT" "$CURL" "$PYTHON3" "$HELPER"; do
    [[ -x "$t" ]] || refuse "required tool $t not found"
done
[[ -d "$EMPTY_HOME" && ! -L "$EMPTY_HOME" && ! -w "$EMPTY_HOME" ]] \
    || refuse "$EMPTY_HOME is not an existing, unwritable directory; git needs it as an empty HOME"
for t in .netrc _netrc .gitconfig .config; do
    [[ ! -e "$EMPTY_HOME/$t" && ! -L "$EMPTY_HOME/$t" ]] || refuse "$EMPTY_HOME holds $t; git needs it as an empty HOME"
done
# git runs the helper through a shell: its path must need no quoting.
[[ "$HELPER" =~ ^/[A-Za-z0-9/._-]+$ ]] || refuse "the kit path $(clean "$KIT_ROOT") has characters a git credential helper path cannot carry"

# ── the branch: a strict pattern before it is used anywhere ──
[[ ${#BRANCH} -le 100 && "$BRANCH" =~ ^agent/[a-z0-9]+(-[a-z0-9]+)+$ ]] \
    || refuse "branch '$(clean "$BRANCH")' is not agent/<client>-<slug> (lower-case letters, digits, '-')"

# ── the repository: a main checkout, not a linked worktree ──
[[ -d "$REPO_ROOT" ]] || refuse "repo_root $(clean "$REPO_ROOT") is not a directory"
REPO_ROOT="$(cd "$REPO_ROOT" && pwd -P)" || refuse "repo_root cannot be entered"
TOP="$("${GITC[@]}" -C "$REPO_ROOT" rev-parse --show-toplevel 2>/dev/null)" || TOP=""
GIT_DIR_ABS="$("${GITC[@]}" -C "$REPO_ROOT" rev-parse --path-format=absolute --git-dir 2>/dev/null)" || GIT_DIR_ABS=""
COMMON_DIR="$("${GITC[@]}" -C "$REPO_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || COMMON_DIR=""
[[ -n "$TOP" && -n "$GIT_DIR_ABS" && -n "$COMMON_DIR" ]] || refuse "$REPO_ROOT is not a git working tree"
TOP="$(cd "$TOP" && pwd -P)"
[[ "$TOP" == "$REPO_ROOT" ]] || refuse "$REPO_ROOT is not the top of its working tree ($(clean "$TOP"))"
GIT_DIR_ABS="$(cd "$GIT_DIR_ABS" 2>/dev/null && pwd -P)" || GIT_DIR_ABS="?"
COMMON_DIR="$(cd "$COMMON_DIR" 2>/dev/null && pwd -P)" || COMMON_DIR="!"
[[ "$GIT_DIR_ABS" == "$COMMON_DIR" ]] \
    || refuse "$REPO_ROOT is a linked worktree; push from the repository's main checkout"
# The ref's value first (no object access), then the object, locally only:
# the source reads never need the network.
SHA="$("${GITC[@]}" -C "$REPO_ROOT" rev-parse --verify --quiet "refs/heads/$BRANCH" 2>/dev/null)" || refuse "branch $BRANCH does not exist in $REPO_ROOT"
[[ "$SHA" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || refuse "branch $BRANCH resolves to something that is not a commit id"
"${GITC[@]}" -C "$REPO_ROOT" cat-file -e "$SHA^{commit}" >/dev/null 2>&1 || refuse "commit $SHA is not in the local object store (or is not a commit)"
SHA="$("${GITC[@]}" -C "$REPO_ROOT" rev-parse --verify --quiet "$SHA^{commit}" 2>/dev/null)" || refuse "branch $BRANCH does not name a commit"
[[ "$SHA" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || refuse "branch $BRANCH resolves to something that is not a commit id"

# ── origin: exactly one URL, github.com / lystening (data only) ──
URLS="$("${GITC[@]}" -C "$REPO_ROOT" config --get-all remote.origin.url 2>/dev/null)" || URLS=""
[[ -n "$URLS" ]] || refuse "$REPO_ROOT has no origin URL"
n=0; while IFS= read -r line; do n=$((n + 1)); done <<<"$URLS"
[[ $n -eq 1 ]] || refuse "origin has $n URLs; expected one"
ORIGIN_URL="$URLS"
MAPPED=""
if [[ "$ORIGIN_URL" =~ ^https://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)$ ]] \
    || [[ "$ORIGIN_URL" =~ ^git@github\.com:([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)$ ]] \
    || [[ "$ORIGIN_URL" =~ ^ssh://git@github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)$ ]]; then
    OWNER="${BASH_REMATCH[1]}" REPO="${BASH_REMATCH[2]}"
    REPO="${REPO%.git}"
    MAPPED=1
fi
[[ -n "$MAPPED" ]] || refuse "origin $(clean "$ORIGIN_URL") is not a github.com URL this script can map (https://github.com/<owner>/<repo>, git@github.com:<owner>/<repo>, ssh://git@github.com/<owner>/<repo>)"
[[ "$OWNER" == lystening ]] \
    || refuse "origin is $OWNER/$(clean "$REPO"): the fleet GitHub App is not installed there; use the documented manual push from the main checkout"
[[ -n "$REPO" && "$REPO" != . && "$REPO" != .. && ${#REPO} -le 100 ]] || refuse "origin names no usable repository"
PUSH_URL="https://github.com/lystening/$REPO.git"
LOCAL_DEFAULT="$("${GITC[@]}" -C "$REPO_ROOT" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)" || LOCAL_DEFAULT=""
LOCAL_DEFAULT="${LOCAL_DEFAULT#origin/}"
[[ -z "$LOCAL_DEFAULT" || "$LOCAL_DEFAULT" != "$BRANCH" ]] || refuse "$BRANCH is the repository's default branch"
OBJ="$("${GITC[@]}" -C "$REPO_ROOT" rev-parse --path-format=absolute --git-path objects 2>/dev/null)" || OBJ=""
[[ "$OBJ" == /* && "$OBJ" != *[[:cntrl:]]* ]] || refuse "cannot find the repository's object store"
OBJ="$(cd "$OBJ" 2>/dev/null && pwd -P)" || OBJ=""
[[ "$OBJ" == /* && "$OBJ" != *[[:cntrl:]]* && -d "$OBJ" ]] || refuse "the repository's object store is not a directory"

# ── the throwaway repository the push runs from ──
# Removed on every exit; PUSH_TMP is set once, by mktemp, and removed only
# when it still names a directory of this run's form under TMPBASE.
TMPBASE="${TMPDIR:-/tmp}"; TMPBASE="${TMPBASE%/}"; [[ -n "$TMPBASE" ]] || TMPBASE=/tmp
[[ -d "$TMPBASE" && "$TMPBASE" == /* && "$TMPBASE" != *[[:cntrl:]]* ]] || refuse "TMPDIR $(clean "$TMPBASE") is not an absolute directory"
cleanup() {
    TOKEN=""
    if [[ -n "${PUSH_TMP:-}" && "$PUSH_TMP" == "$TMPBASE"/fleet-push.* && -d "$PUSH_TMP" && ! -L "$PUSH_TMP" ]]; then
        "${RUN[@]}" rm -rf -- "${PUSH_TMP:?}" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
PUSH_TMP="$("${RUN[@]}" mktemp -d "$TMPBASE/fleet-push.XXXXXXXX")" || refuse "cannot create a temporary directory under $(clean "$TMPBASE")"
"${RUN[@]}" chmod 700 "$PUSH_TMP" || refuse "cannot make the temporary directory private"
PUSH_GIT="$PUSH_TMP/push.git"
"${GITC[@]}" init --quiet --bare --template= "$PUSH_GIT" >/dev/null 2>&1 || refuse "cannot create the temporary push repository"
if ! { "${RUN[@]}" mkdir -p -- "$PUSH_GIT/objects/info" && printf '%s\n' "$OBJ" > "$PUSH_GIT/objects/info/alternates"; }; then
    refuse "cannot point the temporary push repository at the object store"
fi
# No ref in the throwaway repository: the push names the commit id itself,
# so nothing rewriting refs there can change what is sent.
if ! "${GITC[@]}" -C "$PUSH_GIT" cat-file -e "$SHA^{commit}" >/dev/null 2>&1; then
    refuse "commit $SHA cannot be read through the object store"
fi

# ── the token (this shell only): command substitution from the helper ──
TOKEN="$("${RUN[@]}" "$HELPER")" || TOKEN=""
[[ -n "$TOKEN" && "$TOKEN" =~ ^[A-Za-z0-9_.-]+$ ]] || { TOKEN=""; refuse "no installation token (see the line above from fleet-gh-token.sh)"; }

# api METHOD PATH [JSON] — curl with the token as a header on stdin and the
# JSON request body (if any) on fd 3; prints the body, then a last line with
# the HTTP status.
api() {
    local extra=()
    [[ $# -ge 3 ]] && extra=(-H "Content-Type: application/json" --data-binary @/dev/fd/3)
    printf 'Authorization: Bearer %s\nAccept: application/vnd.github+json\nX-GitHub-Api-Version: 2022-11-28\n' "$TOKEN" \
        | "${RUN[@]}" "$CURL" -q -sS --max-time 30 -X "$1" -H @- ${extra[@]+"${extra[@]}"} -w '\n%{http_code}' "$API$2" 2>/dev/null 3<<<"${3:-}"
}
# field PYTHON-EXPR — read api() output on stdin, print one validated value or a reason (exit 1).
jget() {
    "${RUN[@]}" "$PYTHON3" -I -c '
import json, re, sys
raw = sys.stdin.read()
body, _, code = raw.rpartition("\n")
def bad(msg):
    sys.stdout.write(re.sub(r"[^ -~]", "?", msg)[:300] + "\n"); sys.exit(1)
try:
    d = json.loads(body)
except Exception:
    bad("the GitHub API answered with something that is not JSON (HTTP %s)" % code.strip()[:3])
if not code.strip().startswith("2"):
    m = d.get("message") if isinstance(d, dict) else None
    bad("the GitHub API answered HTTP %s%s" % (code.strip()[:3], (": " + str(m)) if m else ""))
what, repo = sys.argv[1], sys.argv[2]
if what == "default":
    v = d.get("default_branch") if isinstance(d, dict) else None
    if not (isinstance(v, str) and re.fullmatch(r"[A-Za-z0-9._/-]{1,200}", v)): bad("the GitHub API returned no usable default branch")
    print(v)
elif what in ("pr", "prs"):
    items = d if what == "prs" else [d]
    if not isinstance(items, list): bad("the GitHub API returned no pull request list")
    if what == "prs" and not items: print(""); sys.exit(0)
    u = items[0].get("html_url") if isinstance(items[0], dict) else None
    if not (isinstance(u, str) and re.fullmatch(r"https://github\.com/lystening/%s/pull/[0-9]{1,9}" % re.escape(repo), u)):
        bad("the GitHub API returned no usable pull request URL")
    print(u)
' "$1" "$REPO"
}

# ── default branch from the host ──
RESP="$(api GET "/repos/lystening/$REPO")" || { TOKEN=""; refuse "the GitHub API call failed (GET /repos/lystening/$REPO; network or curl error)"; }
DEFAULT="$(printf '%s' "$RESP" | jget default)" || { TOKEN=""; refuse "GET /repos/lystening/$REPO: $DEFAULT"; }
[[ "$DEFAULT" != "$BRANCH" ]] || { TOKEN=""; refuse "$BRANCH is the repository's default branch"; }
echo "repo: lystening/$REPO (default branch $DEFAULT), branch $BRANCH at $SHA"

# ── the push: one URL, one refspec, never forced, only this helper ──
rc=0
PORC="$("${GITC[@]}" -C "$PUSH_GIT" \
    -c "credential.helper=$HELPER --git-credential" \
    -c credential.username=x-access-token -c credential.useHttpPath=true \
    -c push.followTags=false -c http.proxy= -c http.sslVerify=true -c http.extraHeader= \
    push --porcelain --no-verify --no-follow-tags --no-recurse-submodules --no-signed \
    "$PUSH_URL" "$SHA:refs/heads/$BRANCH" 2>&1)" || rc=$?
FLAG="" OUT="" EXTRA="" TO=""
while IFS= read -r line; do
    if [[ -z "$FLAG" && "$line" == ?$'\t'"$SHA:refs/heads/$BRANCH"$'\t'* ]]; then FLAG="${line:0:1}"
    elif [[ "$line" == ?$'\t'*$'\t'* ]]; then EXTRA="${EXTRA:-$line}"
    elif [[ "$line" == To\ * ]]; then
        if [[ "$line" == "To $PUSH_URL" && -z "$TO" ]]; then TO=ok; else TO="${line#To }"; fi
    elif [[ -n "$line" && "$line" != Done ]]; then OUT="$line"; fi
done <<<"$PORC"
# git's own answer says where the push went: exactly the push URL, once.
if [[ -n "$TO" && "$TO" != ok ]] || [[ -n "$FLAG" && "$TO" != ok ]]; then
    TOKEN=""; refuse "pushed to an unexpected destination ($(clean "${TO:-none named}")); expected $PUSH_URL"
fi
if [[ -n "$EXTRA" ]]; then
    TOKEN=""; refuse "unexpected ref update in the push answer ($(clean "${EXTRA#??}")); only refs/heads/$BRANCH was requested, nothing was forced"
fi
if [[ $rc -ne 0 || -z "$FLAG" || "$FLAG" == "!" ]]; then
    TOKEN=""; refuse "git push to lystening/$REPO failed (exit $rc${FLAG:+, status $FLAG})${OUT:+: $(clean "$OUT")}; nothing was forced"
fi
case "$FLAG" in
    "=") echo "push: $BRANCH already up to date on lystening/$REPO" ;;
    "*") echo "push: $BRANCH created on lystening/$REPO at $SHA" ;;
    *) echo "push: $BRANCH updated on lystening/$REPO to $SHA" ;;
esac

[[ $DRAFT -eq 1 ]] || { TOKEN=""; exit 0; }

# ── draft pull request: an open one is reported, never duplicated ──
RESP="$(api GET "/repos/lystening/$REPO/pulls?state=open&head=lystening:$BRANCH")" \
    || { TOKEN=""; refuse "the GitHub API call failed (GET pulls; network or curl error)"; }
PR_URL="$(printf '%s' "$RESP" | jget prs)" || { TOKEN=""; refuse "GET pulls: $PR_URL"; }
if [[ -n "$PR_URL" ]]; then
    TOKEN=""; echo "pull request: exists $PR_URL (nothing created)"; exit 0
fi
# The request body: python builds it from the title argument and the body
# file; the shell only holds the finished JSON and hands it to curl on fd 3.
REQ="$("${RUN[@]}" "$PYTHON3" -I -c '
import json, sys
title, body_file, head, base = sys.argv[1:5]
with open(body_file, "rb") as fh:
    body = fh.read(1048577)
if len(body) > 1048576: sys.exit(3)
sys.stdout.write(json.dumps({"title": title, "body": body.decode("utf-8", "replace"), "head": head, "base": base, "draft": True}))
' "$TITLE" "$BODY_FILE" "$BRANCH" "$DEFAULT")" || { TOKEN=""; refuse "cannot build the pull request request body"; }
RESP="$(api POST "/repos/lystening/$REPO/pulls" "$REQ")" || { TOKEN=""; refuse "the GitHub API call failed (POST pulls; network or curl error)"; }
TOKEN=""
PR_URL="$(printf '%s' "$RESP" | jget pr)" || refuse "POST pulls: $PR_URL"
echo "pull request: created draft $PR_URL"
