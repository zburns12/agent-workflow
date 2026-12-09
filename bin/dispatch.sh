#!/usr/bin/env bash
#
# dispatch.sh — create the isolated worktree for a dispatched task.
# Usage: dispatch.sh <repo_root> <client-slug> <task-slug>
# Prints the worktree path on success.

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../drivers/_contract.sh
source "$KIT_ROOT/drivers/_contract.sh"
# Inherited GIT_DIR / GIT_WORK_TREE must not redirect the worktree add below.
isolate_git

REPO_ROOT="${1:?usage: dispatch.sh <repo_root> <client-slug> <task-slug>}"
CLIENT="${2:?missing client-slug}"
SLUG="${3:?missing task-slug}"

WT_BASE="$HOME/code/.worktrees"
WT_PATH="$WT_BASE/${CLIENT}/${SLUG}"
BRANCH="agent/${CLIENT}-${SLUG}"

[[ -d "$REPO_ROOT/.git" ]] || { echo "error: $REPO_ROOT is not a git repo root" >&2; exit 1; }
[[ -e "$WT_PATH" ]] && { echo "error: worktree already exists: $WT_PATH" >&2; exit 1; }
if git -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/$BRANCH"; then
    echo "error: branch already exists: $BRANCH" >&2; exit 1
fi

# Layer 2 (LYS-786) keeps the worker's push settings in per-worktree config,
# which needs extensions.worktreeConfig. With it on, a core.worktree in the
# shared config would apply to every worktree: refuse such a repo up front.
# --includes: a core.worktree from a file the repo config includes applies too
# (FOLLOWUP-2).
if [[ -n "$(git -C "$REPO_ROOT" config --local --includes --get core.worktree 2>/dev/null || true)" ]]; then
    echo "error: $REPO_ROOT sets core.worktree in .git/config; the worker push block needs extensions.worktreeConfig, which would apply it to every worktree. Move it to .git/config.worktree first." >&2
    exit 1
fi
# A remote with an explicit pushurl is not rewritten by pushInsteadOf, so the
# worktree's push block would not cover it (LYS-786 FOLLOWUP-1 #1): fail
# closed. Read once, every scope the main checkout sees (an unscoped read
# follows include.path / includeIf by default).
PUSHURL_REMOTES="$(git -C "$REPO_ROOT" config --get-regexp '^remote\..*\.pushurl$' 2>/dev/null \
    | sed -E 's/^remote\.(.*)\.pushurl .*$/\1/' | sort -u | paste -sd, - || true)"
if [[ -n "$PUSHURL_REMOTES" ]]; then
    echo "error: remote(s) $PUSHURL_REMOTES in $REPO_ROOT set an explicit pushurl, which the worker push block (pushInsteadOf) does not rewrite; remove it (git remote set-url --delete --push <remote> <url>) before dispatching. Nothing was created." >&2
    exit 1
fi

mkdir -p "$WT_BASE/${CLIENT}"

# Base the worktree on the REMOTE's default branch, never on the working dir's
# current HEAD. The working dir is routinely parked on a feature or throwaway
# branch, and cutting from it silently gives the worker a stale or wrong base —
# the diff then reads as "unrelated changes" at review time.

# 1. Refresh remote-tracking refs, or the base is only as fresh as the last fetch.
#    A failed fetch is a warning, not an error: dispatching offline from a slightly
#    stale main beats not dispatching, and the base commit is printed below either
#    way so the review record shows exactly what was used.
if ! git -C "$REPO_ROOT" fetch --quiet origin 2>/dev/null; then
    echo "warn: 'git fetch origin' failed — basing on possibly stale remote-tracking refs" >&2
fi

# 2. Resolve origin's default branch. refs/remotes/origin/HEAD is written at clone
#    time and can be absent (single-branch clones) or stale after a remote rename,
#    so re-ask the remote with --auto when it's missing.
BASE_REF=$(git -C "$REPO_ROOT" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null || true)
if [[ -z "$BASE_REF" ]]; then
    git -C "$REPO_ROOT" remote set-head origin --auto >/dev/null 2>&1 || true
    BASE_REF=$(git -C "$REPO_ROOT" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null || true)
fi
# 3. Last resort for repos whose origin/HEAD cannot be resolved at all.
if [[ -z "$BASE_REF" ]]; then
    for candidate in origin/main origin/master; do
        if git -C "$REPO_ROOT" rev-parse --verify --quiet "$candidate" >/dev/null; then
            BASE_REF="$candidate"; break
        fi
    done
fi
[[ -n "$BASE_REF" ]] || {
    echo "error: cannot resolve origin's default branch in $REPO_ROOT" >&2; exit 1
}

# 4. --no-track: the new branch must have NO upstream. With an upstream of
#    origin/main, a stray 'git push' from a worker resolves toward main, and this
#    pipeline's hard invariant is that nothing reaches main without Zach's approval.
git -C "$REPO_ROOT" worktree add --no-track -b "$BRANCH" "$WT_PATH" "$BASE_REF" >&2
echo "base: ${BASE_REF} @ $(git -C "$REPO_ROOT" rev-parse --short "$BASE_REF")" >&2

# 5. The worktree cannot push (LYS-786, layer 2). Both settings live in the
#    worktree's own config (<common>/worktrees/<id>/config.worktree) and the
#    hooks in <common>/worktrees/<id>/fleet-hooks: outside the worktree, so
#    nothing the worker deletes or edits inside it (its .git file included)
#    removes them, and `git worktree remove` deletes them with the worktree.
#    - url.fleet-worker-push-refused::.pushInsteadOf "" rewrites EVERY push URL
#      (origin, a remote the worker adds, a URL on the command line) to a
#      remote helper that does not exist: git fails before any connection.
#    - core.hooksPath -> fleet-hooks: pre-push refuses (catches a remote with
#      an explicit pushurl, which pushInsteadOf does not rewrite); every other
#      hook name delegates to the repository's own hook, so the repo's commit
#      hooks keep running.
#    The main checkout's config gains only extensions.worktreeConfig=true; its
#    own pushes are unchanged. This stops a worker that pushes because its
#    model decided to. It does not stop one that edits git config outside the
#    worktree or goes looking for credentials (see the drivers' credential
#    block and LYS-786's residual-risk report).
#    Any failure here exits non-zero WITHOUT printing the worktree path, so no
#    driver launches a worker into an unrestricted worktree.
push_block_fail() {
    echo "error: worktree $WT_PATH was created, but its push block could not be applied: $1. Do not launch a worker into it; remove it with bin/closeout.sh." >&2
    exit 1
}
# No --includes here: git reads repository-format extensions from the repo's
# config file itself, never through an include, so this read matches what
# git honours.
if [[ "$(git -C "$REPO_ROOT" config --local --get extensions.worktreeConfig 2>/dev/null || true)" != true ]]; then
    git -C "$REPO_ROOT" config --local extensions.worktreeConfig true \
        || push_block_fail "could not set extensions.worktreeConfig in $REPO_ROOT/.git/config"
fi
WT_ADMIN="$(git -C "$WT_PATH" rev-parse --absolute-git-dir 2>/dev/null)" || WT_ADMIN=""
COMMON_DIR="$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || COMMON_DIR=""
[[ -n "$WT_ADMIN" && -n "$COMMON_DIR" && "$WT_ADMIN" == "$COMMON_DIR/worktrees/"* && -d "$WT_ADMIN" && ! -L "$WT_ADMIN" ]] \
    || push_block_fail "its git admin dir '$WT_ADMIN' is not under '$COMMON_DIR/worktrees/'"
HOOKS_DIR="$WT_ADMIN/fleet-hooks"
mkdir "$HOOKS_DIR" || push_block_fail "could not create $HOOKS_DIR"
cat > "$HOOKS_DIR/pre-push" <<'HOOK' || push_block_fail "could not write $HOOKS_DIR/pre-push"
#!/bin/sh
# fleet worker pre-push hook (bin/dispatch.sh, LYS-786): this worktree belongs
# to a fleet worker, which never pushes. The orchestrator pushes the branch
# from the repository's main checkout after verification.
echo "fleet: push refused — this worktree belongs to a fleet worker. Commit on your branch and stop; the orchestrator pushes after verification." >&2
exit 1
HOOK
cat > "$HOOKS_DIR/fleet-hook-delegate" <<'HOOK' || push_block_fail "could not write $HOOKS_DIR/fleet-hook-delegate"
#!/bin/sh
# fleet worker hook delegate (bin/dispatch.sh, LYS-786): core.hooksPath of this
# worktree points here so pre-push can refuse; every other hook runs the
# repository's own hook of the same name, from the hooks path git would use
# for a commit in the MAIN checkout (FOLLOWUP-3): one unscoped read there, so
# every scope, include.path and includeIf (hasconfig:remote.*.url included)
# is evaluated together, and this worktree's config.worktree override is not
# read. The calling process's repository-local variables (GIT_DIR,
# GIT_WORK_TREE, GIT_CONFIG_COUNT/PARAMETERS, …) are cleared for that read.
# A relative path resolves against the main working tree. Nothing set:
# <common dir>/hooks. Bare main (no checkout): scope by scope (local, global,
# system, with --includes). Resolved at run time; never delegates to itself.
name=${0##*/}
common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || exit 0
main=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
bare=$(git worktree list --porcelain 2>/dev/null | sed -n '2,/^$/{/^bare$/p;}')
orig=
if [ -n "$main" ] && [ -z "$bare" ] && [ -d "$main" ]; then
    orig=$(
        for v in $(git rev-parse --local-env-vars 2>/dev/null); do unset "$v"; done
        cd "$main" 2>/dev/null && git config --type=path --get core.hooksPath 2>/dev/null
    ) || orig=
    case "$orig" in ""|/*|"~/"*) ;; *) orig="$main/$orig" ;; esac
else
    for scope in --local --global --system; do
        orig=$(git config "$scope" --includes --type=path --get core.hooksPath 2>/dev/null) || orig=
        [ -n "$orig" ] && break
    done
fi
[ -n "$orig" ] || orig="$common/hooks"
case "$orig" in "~/"*) orig="$HOME/${orig#"~/"}" ;; esac
[ -f "$orig/$name" ] && [ -x "$orig/$name" ] || exit 0
here=$(cd "${0%/*}" 2>/dev/null && pwd -P) || exit 0
there=$(cd "$orig" 2>/dev/null && pwd -P) || exit 0
[ "$here" = "$there" ] && exit 0
exec "$orig/$name" "$@"
HOOK
for h in applypatch-msg pre-applypatch post-applypatch pre-commit pre-merge-commit prepare-commit-msg \
         commit-msg post-commit pre-rebase post-checkout post-merge post-rewrite pre-auto-gc \
         post-index-change reference-transaction sendemail-validate; do
    ln -s fleet-hook-delegate "$HOOKS_DIR/$h" || push_block_fail "could not link hook $h"
done
chmod 755 "$HOOKS_DIR/pre-push" "$HOOKS_DIR/fleet-hook-delegate" || push_block_fail "could not make the hooks executable"
git -C "$WT_PATH" config --worktree core.hooksPath "$HOOKS_DIR" \
    || push_block_fail "could not set core.hooksPath in the worktree's config"
git -C "$WT_PATH" config --worktree "url.${FLEET_PUSH_REFUSED_HELPER}::.pushInsteadOf" "" \
    || push_block_fail "could not set the push rewrite in the worktree's config"

mkdir -p "$WT_PATH/.agent"

echo "$WT_PATH"
