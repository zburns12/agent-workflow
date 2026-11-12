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
mkdir -p "$WT_PATH/.agent"

echo "$WT_PATH"
