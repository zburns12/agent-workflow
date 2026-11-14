#!/usr/bin/env bash
#
# fleet-ctl.sh — the single sanctioned entry point for the four non-spawn
# operations of the fleet driver contract (drivers/_contract.sh). It cannot
# spawn: workers launch only via bin/launch-worker.sh.
#
# The driver is resolved from the handle's prefix (`t3code:…`, `cmux:…`,
# `herdr:…`, `rex:…`, `mock:…`) — the handle launch-worker.sh printed — so FLEET_BACKEND is never
# consulted here.
#
# Usage:
#   fleet-ctl.sh state  <handle>          # working | blocked | done | dead
#   fleet-ctl.sh output <handle>
#   fleet-ctl.sh prompt <handle> <text>   # text '-' reads it from stdin
#   fleet-ctl.sh kill   <handle>
#
# Exit codes are the contract's: 0 ok, 1 backend failure, 2 usage / bad
# handle, 3 unsupported by this backend (reason on stderr — fall back to the
# dispatch skill's manual read for that backend), 4 refused.
#
# `done` is a claim, never a verdict: verify SUMMARY.md, git log and gates
# in the worktree before acting on it. Never infer `done` from idleness.

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../drivers/_contract.sh
source "$KIT_ROOT/drivers/_contract.sh"

usage() {
    echo "usage: fleet-ctl.sh state|output|kill <handle> | fleet-ctl.sh prompt <handle> <text|->" >&2
    exit "$FLEET_EXIT_USAGE"
}

OP="${1:-}"
case "$OP" in
    state|output|kill) [[ $# -eq 2 ]] || usage ;;
    prompt)            [[ $# -eq 3 ]] || usage ;;
    spawn)
        echo "error: fleet-ctl.sh cannot spawn — workers launch only via bin/launch-worker.sh" >&2
        exit "$FLEET_EXIT_USAGE" ;;
    *) usage ;;
esac
HANDLE="$2"

BACKEND="${HANDLE%%:*}"
if [[ "$HANDLE" != *:?* ]] || ! fleet_is_backend "$BACKEND"; then
    echo "error: handle '$HANDLE' has no known backend prefix (expected one of: $FLEET_BACKENDS, as '<backend>:<id>')" >&2
    exit "$FLEET_EXIT_USAGE"
fi
DRIVER="$KIT_ROOT/drivers/${BACKEND}.sh"
[[ -f "$DRIVER" ]] || { echo "error: no driver for backend '$BACKEND': $DRIVER missing" >&2; exit "$FLEET_EXIT_USAGE"; }

export FLEET_DRIVER_CALLER=fleet-ctl

case "$OP" in
prompt)
    # `-` goes through as `-` with stdin attached; the driver reads it (a
    # large prompt as one argv would hit ARG_MAX). Contract: drivers/_contract.sh.
    exec "$DRIVER" prompt "$HANDLE" "$3"
    ;;
state)
    # Enforce the four-word vocabulary: anything else is `working`.
    STATE="$("$DRIVER" state "$HANDLE")"   # non-zero (incl. 3) propagates via set -e
    case "$STATE" in
        working|blocked|done|dead) echo "$STATE" ;;
        *)
            echo "warn: drivers/${BACKEND}.sh state returned '$STATE' — outside the contract vocabulary, reporting working" >&2
            echo working ;;
    esac
    ;;
*)
    exec "$DRIVER" "$OP" "$HANDLE"
    ;;
esac
