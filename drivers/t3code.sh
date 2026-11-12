#!/usr/bin/env bash
#
# drivers/t3code.sh — fleet driver for the T3 Code control plane. Contract:
# drivers/_contract.sh. Handle: t3code:<threadId>.
#
# spawn is the former `t3)` branch of bin/launch-worker.sh, moved with its
# behaviour preserved: creates a T3 thread via the direct WS client
# (t3/ws-client.mjs), with T3-owned worktree isolation
# (bootstrap.prepareWorktree, startFromOrigin) and a hard model pin per tier.
# Emits thread ID + handle + worktree path on stdout for the ledger.
#
# Denial protocol (SP-7 v2): on any failure spawn prints the exact
# invocation, exit code, and a failure-layer triage (transport / server /
# provider). The orchestrator records that output and STOPS — no alternate
# launch paths, no direct provider CLI invocation, no spec edits.
#
# prompt / state / output / kill: unsupported until LYS-698.

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=_contract.sh
source "$KIT_ROOT/drivers/_contract.sh"

OP="${1:-}"
[[ $# -gt 0 ]] && shift
case "$OP" in
    spawn|prompt|state|output|kill) ;;
    *) echo "usage: drivers/t3code.sh spawn|prompt|state|output|kill ..." >&2; exit "$FLEET_EXIT_USAGE" ;;
esac
fleet_require_caller t3code "$OP"

if [[ "$OP" != "spawn" ]]; then
    fleet_handle_id t3code "${1:-}" >/dev/null
    fleet_unsupported t3code "$OP" "not implemented until LYS-698; open the thread in T3 Code and read it there"
fi

# shellcheck source=../t3/t3.env
source "$KIT_ROOT/t3/t3.env"

fleet_parse_spawn_args "$@"
CLIENT="$SPAWN_CLIENT" SLUG="$SPAWN_SLUG" TIER="$SPAWN_TIER" SPEC="$SPAWN_SPEC"
REPO="$SPAWN_REPO" BASE="$SPAWN_BASE" BRANCH="$SPAWN_BRANCH"
INSTANCE="$SPAWN_AGENT" MODEL="$SPAWN_MODEL"

# No token, no launch (§7.2).
if [[ -z "${T3CODE_THREADS_TOKEN:-}" ]]; then
    echo "error: T3CODE_THREADS_TOKEN not set — mint with bin/t3-serve.sh token. No token, no launch." >&2
    exit 1
fi
T3_WS_URL="${T3_WS_URL:-http://127.0.0.1:${T3_PORT}}"
export T3_WS_URL T3CODE_THREADS_TOKEN

# Resolve the base branch the worktree is cut from. Same rule as
# dispatch.sh: origin's default branch, never the working dir's HEAD.
if [[ -z "$BASE" ]]; then
    BASE="$(git -C "$REPO" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||' || true)"
    [[ -n "$BASE" ]] || BASE="main"
fi

if git -C "$REPO" show-ref --verify --quiet "refs/heads/$BRANCH"; then
    echo "error: branch already exists: $BRANCH" >&2; exit 1
fi

# Runtime mode: 'auto' mirrors the v1 stance (classifier-mediated, repo
# allowlist wins). Full-access requires Zach's per-repo approval AND a
# probation-verified worktree-before-execution guarantee (P-4).
RUNTIME_MODE="${T3_RUNTIME_MODE:-auto}"

set +e
OUT="$(node "$KIT_ROOT/t3/ws-client.mjs" start-turn \
    --cwd "$REPO" \
    --title "${CLIENT}/${SLUG}" \
    --instance "$INSTANCE" \
    --model "$MODEL" \
    --runtime-mode "$RUNTIME_MODE" \
    --branch "$BRANCH" \
    --base-branch "$BASE" \
    --start-from-origin \
    --spec-file "$SPEC" 2>&1)"
RC=$?
set -e

if [[ $RC -ne 0 ]]; then
    # SP-7 v2 failure-layer triage. Record verbatim; stop; report.
    echo "LAUNCH FAILED (exit $RC)" >&2
    echo "invocation: launch-worker.sh --client $CLIENT --task-slug $SLUG --tier $TIER --spec $SPEC --repo $REPO --base $BASE [FLEET_CONTROL_PLANE=t3]" >&2
    echo "output: $OUT" >&2
    HTTP_STATUS="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$T3_WS_URL/api/auth/session" 2>/dev/null || echo unreachable)"
    echo "server reachability: $T3_WS_URL -> $HTTP_STATUS" >&2
    if [[ "$HTTP_STATUS" == "unreachable" || "$HTTP_STATUS" == "000" ]]; then
        echo "layer triage: SERVER-layer (T3 serve not reachable)" >&2
    elif [[ "$OUT" == *"websocket-ticket"* || "$OUT" == *"failed to open"* ]]; then
        echo "layer triage: TRANSPORT-layer (ws-client auth/handshake — check token validity and contract drift vs pinned t3@${T3_VERSION})" >&2
    elif [[ "$OUT" == *"rpc failure"* ]]; then
        echo "layer triage: SERVER-layer (command rejected — schema/validation or provider-layer surfaced through RPC; read the rpc failure payload)" >&2
    else
        echo "layer triage: UNATTRIBUTED — do not guess; escalate with this output" >&2
    fi
    exit "$RC"
fi

RESULT_LINE="$(echo "$OUT" | tail -1)"
THREAD_ID="$(echo "$RESULT_LINE" | python3 -c 'import json,sys; print(json.load(sys.stdin)["threadId"])')"
WT_PATH="$(echo "$RESULT_LINE" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("worktreePath") or "")')"
SESSION_STATUS="$(echo "$RESULT_LINE" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("sessionStatus") or "")')"
SESSION_ERROR="$(echo "$RESULT_LINE" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("sessionError") or "")')"

echo "thread: $THREAD_ID"
echo "handle: t3code:$THREAD_ID"
echo "branch: $BRANCH"
echo "base: $BASE (startFromOrigin)"
echo "model: ${INSTANCE}/${MODEL} (pinned — verify pass-through per P-3)"
if [[ -n "$WT_PATH" ]]; then
    echo "worktree: $WT_PATH"
else
    echo "worktree: NOT-REPORTED — thread launched but worktreePath never appeared in the shell snapshot. Treat as a P-4 isolation failure: interrupt the thread and investigate before any auto-mode work." >&2
    exit 1
fi
if [[ "$SESSION_STATUS" == "error" ]]; then
    echo "LAUNCH DEGRADED: provider session errored after thread creation." >&2
    echo "layer triage: PROVIDER-layer — $SESSION_ERROR" >&2
    echo "The thread and worktree exist; the harness never started. Fix the provider instance config on the T3 server, then 'send' a turn to thread $THREAD_ID — do not re-launch." >&2
    exit 1
fi
# KNOWN LATENT BEHAVIOUR, preserved verbatim from launch-worker.sh (LYS-697 is
# a move, not a fix): this is the script's last command, so when the server
# reported no sessionStatus the driver exits 1 with no stderr even though the
# thread and worktree lines above are complete. Flagged for LYS-698.
[[ -n "$SESSION_STATUS" ]] && echo "session: $SESSION_STATUS"
