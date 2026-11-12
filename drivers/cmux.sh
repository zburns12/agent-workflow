#!/usr/bin/env bash
#
# drivers/cmux.sh — fleet driver for the cmux control plane. Contract:
# drivers/_contract.sh. Handle: cmux:<client>/<slug> — the name of the
# ephemeral workspace the dispatch skill creates for the task.
#
# spawn is the former `cmux)` branch of bin/launch-worker.sh, moved with its
# behaviour preserved (v1 path): worktree via bin/dispatch.sh (which applies
# its own origin-default-branch rule, so --base is ignored exactly as before);
# workspace creation and the pane launch remain the dispatch skill's steps
# (cmux CLI + provider CLI with --model pin and the repo's committed
# permission envelope). This driver runs no cmux command.
#
# prompt / state / output / kill: unsupported (LYS-700 decides cmux's fate).
# Read the pane with `cmux read-screen`, per the dispatch skill.

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=_contract.sh
source "$KIT_ROOT/drivers/_contract.sh"
isolate_git

OP="${1:-}"
[[ $# -gt 0 ]] && shift
case "$OP" in
    spawn|prompt|state|output|kill) ;;
    *) echo "usage: drivers/cmux.sh spawn|prompt|state|output|kill ..." >&2; exit "$FLEET_EXIT_USAGE" ;;
esac
fleet_require_caller cmux "$OP"

if [[ "$OP" != "spawn" ]]; then
    fleet_handle_id cmux "${1:-}" >/dev/null
    fleet_unsupported cmux "$OP" "the pane is launched by the dispatch skill, not this driver; use 'cmux read-screen' on the task's pane"
fi

fleet_parse_spawn_args "$@"
CLIENT="$SPAWN_CLIENT" SLUG="$SPAWN_SLUG" SPEC="$SPAWN_SPEC"
REPO="$SPAWN_REPO" BRANCH="$SPAWN_BRANCH" MODEL="$SPAWN_MODEL"

# dispatch.sh derives the branch from client/slug itself; refuse rather than
# report a branch it did not create.
if [[ "$BRANCH" != "agent/${CLIENT}-${SLUG}" ]]; then
    echo "error: cmux driver only supports branch agent/${CLIENT}-${SLUG} (dispatch.sh derives it); got $BRANCH" >&2
    exit "$FLEET_EXIT_USAGE"
fi

WT_PATH="$("$KIT_ROOT/bin/dispatch.sh" "$REPO" "$CLIENT" "$SLUG")"
echo "handle: cmux:${CLIENT}/${SLUG}"
echo "worktree: $WT_PATH"
echo "branch: $BRANCH"
echo "model: $MODEL (pinned — pass it explicitly to the harness CLI)"
echo "next: per the dispatch skill — copy $SPEC to $WT_PATH/.agent/SPEC.md; cmux workspace ${CLIENT}/${SLUG} at $WT_PATH; launch the tier's harness there with --model $MODEL"
