#!/usr/bin/env bash
#
# drivers/mock.sh — fleet driver with no backend behind it, for proving the
# seam (bin/fleet-selftest.sh). Contract: drivers/_contract.sh.
# Handle: mock:<id>. Implements all five operations.
#
# State lives under FLEET_MOCK_DIR (default ${TMPDIR:-/tmp}/fleet-mock):
#   <dir>/<id>/state       one word; the "backend's report" (see state below)
#   <dir>/<id>/transcript  spec + every prompt, in order; what `output` prints
#   <dir>/worktrees/<id>   the worktree spawn cut with `git worktree add`
# A test plays the backend by writing <dir>/<id>/state directly — that is the
# only way to reach `blocked` or `done`, matching the contract rule that
# those two are reported by a backend, never inferred.
#
# No external dependency beyond git (needed to cut a real worktree so the
# reported path is real).

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=_contract.sh
source "$KIT_ROOT/drivers/_contract.sh"

# isolate_git — clear every repository-selection variable git honours, so
# `git -C <dir>` really means <dir>. Inherited GIT_DIR / GIT_WORK_TREE (a git
# hook, `git rebase --exec`, a user shell) would otherwise point init / add /
# commit / worktree add at the LIVE repository; -C does not override them.
isolate_git() {
    local vars
    vars="$(git rev-parse --local-env-vars 2>/dev/null || true)"
    # shellcheck disable=SC2086
    [[ -n "$vars" ]] && unset $vars
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
        GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_NAMESPACE \
        GIT_PREFIX GIT_CONFIG_PARAMETERS
}
isolate_git

MOCK_DIR="${FLEET_MOCK_DIR:-${TMPDIR:-/tmp}/fleet-mock}"
MOCK_DIR="${MOCK_DIR%/}"

OP="${1:-}"
[[ $# -gt 0 ]] && shift
case "$OP" in
    spawn|prompt|state|output|kill) ;;
    *) echo "usage: drivers/mock.sh spawn|prompt|state|output|kill ..." >&2; exit "$FLEET_EXIT_USAGE" ;;
esac
fleet_require_caller mock "$OP"

# mock_worker_dir HANDLE — print the worker's state dir path (may not exist).
mock_worker_dir() {
    local id
    id="$(fleet_handle_id mock "$1")"
    if [[ ! "$id" =~ ^[A-Za-z0-9._-]+$ || "$id" == "." || "$id" == ".." ]]; then
        echo "error: malformed mock handle id '$id'" >&2; exit "$FLEET_EXIT_USAGE"
    fi
    echo "$MOCK_DIR/$id"
}

case "$OP" in
spawn)
    fleet_parse_spawn_args "$@"
    [[ -f "$SPAWN_SPEC" ]] || { echo "error: spec not found: $SPAWN_SPEC" >&2; exit 1; }
    if git -C "$SPAWN_REPO" show-ref --verify --quiet "refs/heads/$SPAWN_BRANCH"; then
        echo "error: branch already exists: $SPAWN_BRANCH" >&2; exit 1
    fi
    BASE="$SPAWN_BASE"
    if [[ -z "$BASE" ]]; then
        BASE="$(git -C "$SPAWN_REPO" symbolic-ref --short HEAD)"
    fi
    mkdir -p "$MOCK_DIR/worktrees"
    WDIR="$(mktemp -d "$MOCK_DIR/w.XXXXXX")"
    ID="$(basename "$WDIR")"
    WT_PATH="$MOCK_DIR/worktrees/$ID"
    git -C "$SPAWN_REPO" worktree add --quiet --no-track -b "$SPAWN_BRANCH" "$WT_PATH" "$BASE" >&2
    mkdir -p "$WT_PATH/.agent"
    echo working > "$WDIR/state"
    {
        echo "[spawn] ${SPAWN_CLIENT}/${SPAWN_SLUG} tier=${SPAWN_TIER} agent=${SPAWN_AGENT} model=${SPAWN_MODEL}"
        cat "$SPAWN_SPEC"
    } > "$WDIR/transcript"
    echo "handle: mock:$ID"
    echo "worktree: $WT_PATH"
    echo "branch: $SPAWN_BRANCH"
    echo "base: $BASE"
    echo "model: ${SPAWN_AGENT}/${SPAWN_MODEL}"
    ;;
prompt)
    WDIR="$(mock_worker_dir "${1:-}")"
    [[ $# -ge 2 ]] || { echo "usage: drivers/mock.sh prompt <handle> <text>" >&2; exit "$FLEET_EXIT_USAGE"; }
    [[ -d "$WDIR" ]] || { echo "error: no such mock worker: $1" >&2; exit 1; }
    if [[ "$(cat "$WDIR/state" 2>/dev/null || true)" == "dead" ]]; then
        echo "error: mock worker is dead: $1" >&2; exit 1
    fi
    printf '[prompt] %s\n' "$2" >> "$WDIR/transcript"
    ;;
state)
    WDIR="$(mock_worker_dir "${1:-}")"
    if [[ ! -d "$WDIR" ]]; then
        echo dead
        exit 0
    fi
    REPORTED="$(cat "$WDIR/state" 2>/dev/null || true)"
    case "$REPORTED" in
        blocked|done|dead) echo "$REPORTED" ;;
        *) echo working ;;   # working, empty, or unrecognised -> working
    esac
    ;;
output)
    WDIR="$(mock_worker_dir "${1:-}")"
    [[ -f "$WDIR/transcript" ]] || { echo "error: no such mock worker: $1" >&2; exit 1; }
    cat "$WDIR/transcript"
    ;;
kill)
    WDIR="$(mock_worker_dir "${1:-}")"
    # Idempotent; leaves the worktree for closeout.sh, per the contract.
    if [[ -d "$WDIR" ]]; then
        echo dead > "$WDIR/state"
    fi
    ;;
esac
