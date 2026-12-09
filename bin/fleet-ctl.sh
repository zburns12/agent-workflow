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
#   fleet-ctl.sh blockinfo <handle>       # kind=<human|transient|unknown|none> reason=<token>
#   fleet-ctl.sh retry  <handle> [--owner <id>]
#
# blockinfo and retry (LYS-794) are rex only; every other backend answers
# exit 3. blockinfo says WHY a worker is blocked: `human` (a permission
# prompt, a question, a dialog, the folder-trust dialog), `transient` (the
# claude StopFailure record carries a transient class token — rate-limit,
# overloaded, unavailable, network — that drivers/rex-status.sh decided from
# the STRUCTURED error fields, never from text), `unknown` (anything else,
# including auth / 401 / 403, policy or guardrail refusals, quota and billing,
# and every record without a token, so Pi and codex blocks — never retried),
# `none` (not blocked). The reason is a fixed token, never the worker's text.
# `state` is unchanged.
# retry sends ONE fixed continue turn (drivers/rex.sh REX_RETRY_TURN) to a
# `transient` worker, in three steps: the driver's read-only check; the
# ledger (bin/fleet-task.sh retried) counts the retry on the caller's open
# task for that handle and refuses past 2 per task or within
# ${FLEET_RETRY_MIN_WAIT:-60} s of the last one; then the driver re-reads the
# kind and sends. The count is written before the send, so a failed send stays
# counted. Any refusal is one `REFUSED:` line (kind and reason token), exit 1,
# nothing sent. Nothing calls retry automatically, and past the bound the task
# goes to Zach. `prompt` still refuses a blocked worker.
# Residual risk: retry sends Enter. A permission prompt appearing in the
# instant between the last check and the end of the paste-and-Enter can
# receive it; the checks make that unlikely, not impossible (a retry only
# happens once the turn stopped on an API error, with no tool call pending).
# Every check runs before the paste, so a refused retry leaves no text in the
# worker's input. A human block read right after the key prints `WARNING:`
# and exits non-zero — check the session then.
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
    echo "usage: fleet-ctl.sh state|output|kill|blockinfo <handle> | fleet-ctl.sh prompt <handle> <text|-> | fleet-ctl.sh retry <handle> [--owner <id>]" >&2
    exit "$FLEET_EXIT_USAGE"
}

OP="${1:-}"
case "$OP" in
    state|output|kill|blockinfo) [[ $# -eq 2 ]] || usage ;;
    retry)             [[ $# -eq 2 || ( $# -eq 4 && "$3" == "--owner" ) ]] || usage ;;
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
blockinfo|retry)
    [[ "$BACKEND" == rex ]] || fleet_unsupported "$BACKEND" "$OP" "only the rex backend reports why a worker is blocked (LYS-794)"
    if [[ "$OP" == blockinfo ]]; then
        LINE="$("$DRIVER" blockinfo "$HANDLE")"   # non-zero propagates via set -e
        [[ "$LINE" =~ ^kind=(human|transient|unknown|none)\ reason=[a-z][a-z0-9-]{0,31}$ ]] \
            || { echo "error: drivers/rex.sh blockinfo returned a line outside the contract shape" >&2; exit "$FLEET_EXIT_FAILED"; }
        echo "$LINE"
        exit 0
    fi
    # 1. the driver's read-only check (provenance, pid, kind == transient).
    LINE="$("$DRIVER" retry "$HANDLE" --check)"   # a refusal exits 1 with its REFUSED: line
    if [[ ! "$LINE" =~ ^kind=transient\ reason=([a-z][a-z0-9-]{0,31})$ ]]; then
        echo "error: drivers/rex.sh retry --check returned a line outside the contract shape; nothing was sent" >&2
        exit "$FLEET_EXIT_FAILED"
    fi
    REASON="${BASH_REMATCH[1]}"
    # 2. the bound, in the ledger, BEFORE anything is sent.
    LEDGER_ERR="$(mktemp "${TMPDIR:-/tmp}/fleet-ctl-retry.XXXXXX")" \
        || { echo "REFUSED: retry $HANDLE: kind=transient reason=$REASON — cannot make a temp file for the ledger. Nothing was sent." >&2; exit "$FLEET_EXIT_FAILED"; }
    trap 'rm -f "$LEDGER_ERR"' EXIT
    OWNER_ARGS=()
    [[ $# -eq 4 ]] && OWNER_ARGS=(--owner "$4")
    LRC=0
    "$KIT_ROOT/bin/fleet-task.sh" retried --handle "$HANDLE" --reason "$REASON" ${OWNER_ARGS[@]+"${OWNER_ARGS[@]}"} \
        >/dev/null 2>"$LEDGER_ERR" </dev/null || LRC=$?
    if [[ $LRC -ne 0 ]]; then
        WHY="$(head -c 2000 "$LEDGER_ERR" | LC_ALL=C tr '\n\t' '  ' | LC_ALL=C tr -d '\000-\037\177')"
        WHY="${WHY#REFUSED: }"
        echo "REFUSED: retry $HANDLE: kind=transient reason=$REASON — the task ledger refused or failed (exit $LRC): ${WHY:-no message}. Nothing was sent." >&2
        exit "$FLEET_EXIT_FAILED"
    fi
    # 3. the driver re-reads the kind immediately before sending.
    SRC=0
    "$DRIVER" retry "$HANDLE" || SRC=$?
    if [[ $SRC -ne 0 ]]; then
        echo "error: retry $HANDLE: the retry was counted in the task ledger before the send, and stays counted; the send did not complete (above)." >&2
        exit "$SRC"
    fi
    exit 0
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
