#!/usr/bin/env bash
#
# closeout.sh — tear down a task's worktree and branch after review.
# Usage: closeout.sh <repo_root> <client-slug> <task-slug> [--force]
#
# Behavior:
#   1. Archives the worktree's .agent/ artifacts (SPEC, SUMMARY) to
#      ~/code/agent-workflow/archive/{client}/{slug}/ before teardown.
#   2. Locates the worktree via `git worktree list` (T3 or cmux path) and
#      removes it with --force ALWAYS — every worktree carries
#      untracked .agent/ scratch by design, so plain removal always fails.
#   3. Deletes the branch with safe -d. Only --force uses -D, i.e. only
#      when Zach explicitly discards unmerged work. The worktree flag and
#      the branch flag are deliberately independent safeties.

set -euo pipefail

REPO_ROOT="${1:?usage: closeout.sh <repo_root> <client-slug> <task-slug> [--force]}"
CLIENT="${2:?missing client-slug}"
SLUG="${3:?missing task-slug}"
FORCE="${4:-}"

BRANCH="agent/${CLIENT}-${SLUG}"

# Resolve the worktree from git itself, by branch — T3-created worktrees live
# wherever T3 put them (~/.t3/worktrees/...), cmux-era ones under
# ~/code/.worktrees/{client}/{slug}. Never compute the path from convention
# when git can tell us the truth (§3.1 of the T3 migration patch).
WT_PATH="$(git -C "$REPO_ROOT" worktree list --porcelain \
    | awk -v b="branch refs/heads/${BRANCH}" '/^worktree /{wt=substr($0,10)} $0==b{print wt; exit}')"
[[ -n "$WT_PATH" ]] || WT_PATH="$HOME/code/.worktrees/${CLIENT}/${SLUG}"
ARCHIVE_DIR="$HOME/code/agent-workflow/archive/${CLIENT}/${SLUG}"

if [[ -d "$WT_PATH/.agent" ]]; then
    mkdir -p "$ARCHIVE_DIR"
    cp -R "$WT_PATH/.agent/." "$ARCHIVE_DIR/"
    echo "archived agent artifacts: $ARCHIVE_DIR"
fi

if [[ -d "$WT_PATH" ]]; then
    git -C "$REPO_ROOT" worktree remove --force "$WT_PATH"
    echo "removed worktree: $WT_PATH"
else
    echo "worktree already gone: $WT_PATH"
fi

if git -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/$BRANCH"; then
    if [[ "$FORCE" == "--force" ]]; then
        git -C "$REPO_ROOT" branch -D "$BRANCH"
        echo "force-deleted branch: $BRANCH"
    else
        git -C "$REPO_ROOT" branch -d "$BRANCH" \
            && echo "deleted merged branch: $BRANCH" \
            || { echo "branch not merged — leaving it. Pass --force to discard." >&2; exit 1; }
    fi
fi

git -C "$REPO_ROOT" worktree prune
