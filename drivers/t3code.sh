#!/usr/bin/env bash
#
# drivers/t3code.sh — fleet driver for the T3 Code control plane. Contract:
# drivers/_contract.sh. Handle: t3code:<threadId>. Implements all five
# operations against the pinned t3 server (t3/t3.env T3_VERSION) through the
# direct WS client (t3/ws-client.mjs, orchestration V2):
#
#   spawn   ws-client start-turn — orchestration.launchThread with a worktree
#           workspace strategy (T3 cuts the worktree server-side, from origin)
#           and the spec as the first message; hard model pin per tier.
#           Emits thread ID + handle + worktree path on stdout for the ledger.
#   prompt  ws-client send-turn — message.dispatch on the existing thread with
#           the thread's own model selection; runtime mode is thread state and
#           stays as it is. Queues behind a live run, never steers it.
#   state   ws-client thread-state -> t3code_map_state (table below).
#   output  ws-client thread-output — the thread's turn items as readable text.
#   kill    ws-client stop-thread --archive — always thread.stop first (it
#           also stops delegated tasks; archive alone stops nothing), force-
#           stop after a grace period if a run or ANY pending background task
#           is still live, then thread.archive. Idempotent. Never removes the
#           worktree (closeout.sh's job).
#
# Denial protocol (SP-7 v2): on any spawn failure this prints the exact
# invocation, exit code, and a failure-layer triage (transport / server /
# provider). The orchestrator records that output and STOPS — no alternate
# launch paths, no direct provider CLI invocation, no spec edits.
#
# ── State mapping (t3@0.1.8, packages/contracts/src/orchestrationV2.ts) ─────
# Input: the thread's shell row (OrchestrationV2ThreadShell) from the live
# subscribeShell snapshot, else orchestration.getArchivedShellSnapshot.
# Checked in this order; the first matching row wins.
#
#   thread not in either snapshot (never existed / deleted) ...... dead
#   archivedAt set, or found only among archived threads ......... dead
#   deletedAt set ................................................ dead
#   pendingRuntimeRequest of a USER kind, blocking != false ...... blocked
#     user kinds (positively listed): command, file-read, file-change,
#     mcp-elicitation, permission, dynamic_tool_call, user_input — the
#     kinds upstream's agent awareness reports as waiting_for_approval /
#     waiting_for_input (packages/shared/src/agentAwareness.ts
#     resolveThreadAwarenessPhaseV2).
#     auth_refresh -> fall through: upstream excludes it ("does not present
#     authentication refreshes as user approvals" -> running).
#     any other / unknown kind -> fall through (never guessed).
#     blocking:false = an async question the run keeps working past -> fall
#     through.
#   status (OrchestrationV2ShellThreadStatus = "idle" + RunStatus):
#     idle         no run yet ..................................... working
#     preparing    worktree/setup before the provider turn ........ working
#     queued       waiting for an earlier run ..................... working
#     starting     provider session starting ...................... working
#     running      provider turn in progress ...................... working
#     waiting      provider turn ended, post-turn capture pending
#                  (RunExecutionService persists a completed turn as
#                  "waiting" until the checkpoint lands) — NOT a user
#                  wait ........................................... working
#     completed    run finished and finalized ..................... done
#                  …unless pendingBackgroundTasks holds completion —
#                  upstream backgroundWorkHoldsCompletion: some task
#                  with awaited === true, or of kind subagent /
#                  background_task (command / monitor hold only when
#                  awaited) .......................................... working
#     interrupted  stopped by a user/orchestrator interrupt; the
#                  thread still takes turns — not a completion,
#                  not an error ................................... working
#     failed       the run errored (provider/transport/permission/
#                  validation) ..................................... dead
#                  …unless the server reports an auto-resuming
#                  usage-limit recovery for that run (limitRecovery
#                  .autoResume) ................................... working
#     cancelled    run cancelled before/while running ............. working
#     rolled_back  run discarded by a checkpoint rollback ......... working
#     anything else, or empty ..................................... working
# `done` is only a claim: verify SUMMARY.md, git log and gates first.

# t3code_background_holds TASK... — upstream backgroundWorkHoldsCompletion
# (packages/shared/src/orchestrationV2PendingBackgroundWork.ts). Each TASK is
# `kind:awaited` from pendingBackgroundTasks (awaited = true|false). True when
# any task is awaited, or is a subagent / background_task.
t3code_background_holds() {
    local task kind awaited
    for task in "$@"; do
        kind="${task%%:*}" awaited="${task#*:}"
        [[ "$awaited" == "true" ]] && return 0
        case "$kind" in subagent|background_task) return 0 ;; esac
    done
    return 1
}

# t3code_map_state FOUND ARCHIVED DELETED STATUS REQ_KIND REQ_BLOCKING
#                  AUTORESUME [TASK...]
# Pure function of the shell-row fields (booleans as true/false; REQ_KIND
# empty = no pending request; TASK as in t3code_background_holds); prints one
# contract word. No socket, no environment — bin/fleet-selftest.sh feeds it
# every contract status, request kind and task shape plus unknown/empty values.
t3code_map_state() {
    local found="${1:-}" archived="${2:-}" deleted="${3:-}" status="${4:-}" \
        req_kind="${5:-}" req_blocking="${6:-}" autoresume="${7:-}"
    shift $(( $# < 7 ? $# : 7 ))
    if [[ "$found" != "true" || "$archived" == "true" || "$deleted" == "true" ]]; then
        echo dead; return 0
    fi
    if [[ "$req_blocking" != "false" ]]; then
        case "$req_kind" in
            command|file-read|file-change|mcp-elicitation|permission|dynamic_tool_call|user_input)
                echo blocked; return 0 ;;
        esac   # "", auth_refresh, unknown kinds: fall through
    fi
    case "$status" in
        completed)
            if t3code_background_holds "$@"; then echo working; else echo done; fi ;;
        failed)
            if [[ "$autoresume" == "true" ]]; then echo working; else echo dead; fi ;;
        *) echo working ;;   # idle preparing queued starting running waiting
                             # interrupted cancelled rolled_back, unknown, empty
    esac
}

# Sourced (bin/fleet-selftest.sh): define the function only.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    return 0
fi

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=_contract.sh
source "$KIT_ROOT/drivers/_contract.sh"
isolate_git

OP="${1:-}"
[[ $# -gt 0 ]] && shift
case "$OP" in
    spawn|prompt|state|output|kill) ;;
    *) echo "usage: drivers/t3code.sh spawn|prompt|state|output|kill ..." >&2; exit "$FLEET_EXIT_USAGE" ;;
esac
fleet_require_caller t3code "$OP"

THREAD_ID=""
if [[ "$OP" != "spawn" ]]; then
    THREAD_ID="$(fleet_handle_id t3code "${1:-}")"
    if [[ ! "$THREAD_ID" =~ ^[A-Za-z0-9._:-]+$ ]]; then
        echo "error: malformed t3code handle id '$THREAD_ID'" >&2; exit "$FLEET_EXIT_USAGE"
    fi
    if [[ "$OP" == "prompt" && $# -lt 2 ]]; then
        echo "usage: drivers/t3code.sh prompt <handle> <text>" >&2; exit "$FLEET_EXIT_USAGE"
    fi
fi

# shellcheck source=../t3/t3.env
source "$KIT_ROOT/t3/t3.env"

# No token, no call (§7.2).
if [[ -z "${T3CODE_THREADS_TOKEN:-}" ]]; then
    echo "error: T3CODE_THREADS_TOKEN not set — mint with bin/t3-serve.sh token. No token, no launch." >&2
    exit 1
fi
T3_WS_URL="${T3_WS_URL:-http://127.0.0.1:${T3_PORT}}"
export T3_WS_URL T3CODE_THREADS_TOKEN
WS_CLIENT="$KIT_ROOT/t3/ws-client.mjs"

# json_field JSON KEY — print one top-level field ('' for null/missing;
# booleans as true/false). JSON goes to python on stdin, never argv: a large
# ws-client response must not hit ARG_MAX.
json_field() {
    python3 -c '
import json, sys
v = json.load(sys.stdin).get(sys.argv[1])
print("" if v is None else ("true" if v is True else "false" if v is False else v))
' "$2" <<<"$1"
}

case "$OP" in
state)
    OUT="$(node "$WS_CLIENT" thread-state --thread-id "$THREAD_ID")" \
        || { echo "error: t3code state: ws-client thread-state failed for $THREAD_ID" >&2; exit 1; }
    # One line of fields; task tokens are kind:awaited with whitespace and
    # colons stripped from kind so the token stays one word.
    FIELDS="$(python3 -c '
import json, re, sys
d = json.load(sys.stdin)
b = lambda v: "true" if v is True else "false"
p = d.get("pendingRuntimeRequest") or {}
kind = re.sub(r"[^A-Za-z0-9_-]", "", str(p.get("kind") or "")) or "-"
blocking = "false" if p.get("blocking") is False else "true"
status = re.sub(r"[^A-Za-z0-9_-]", "", str(d.get("status") or "")) or "-"
tasks = ["%s:%s" % (re.sub(r"[^A-Za-z0-9_-]", "", str(t.get("kind") or "")) or "unknown", b(t.get("awaited")))
         for t in (d.get("pendingBackgroundTasks") or [])]
print(" ".join([b(d.get("found")), b(d.get("archived")), b(d.get("deleted")), status,
                kind, blocking, b(d.get("autoResumePending"))] + tasks))
' <<<"$OUT")"
    # shellcheck disable=SC2086  # deliberate word split of sanitized tokens
    set -- $FIELDS
    [[ "$4" == "-" ]] && set -- "$1" "$2" "$3" "" "${@:5}"
    [[ "$5" == "-" ]] && set -- "$1" "$2" "$3" "$4" "" "${@:6}"
    t3code_map_state "$@"
    exit 0
    ;;
output)
    OUT="$(node "$WS_CLIENT" thread-output --thread-id "$THREAD_ID")" \
        || { echo "error: t3code output: ws-client thread-output failed for $THREAD_ID" >&2; exit 1; }
    python3 -c '
import json, sys
d = json.load(sys.stdin)
handle = "t3code:" + d["threadId"]
if not d.get("found"):
    sys.stderr.write("error: no such thread: %s\n" % handle)
    sys.exit(1)
print("# %s (%s)" % (d.get("title") or "(untitled)", handle))
runs = d.get("runs") or []
if runs:
    print("runs: " + ", ".join("#%s %s" % (r.get("ordinal"), r.get("status")) for r in runs))
items = d.get("items") or []
for it in items:
    t = it.get("type")
    if t == "reasoning":
        continue
    print()
    if t in ("user_message", "assistant_message", "system_message"):
        status = " (%s)" % it["status"] if it.get("status") == "pending" else ""
        print("[%s%s]" % (t.split("_")[0], status))
        print((it.get("text") or "").rstrip())
    else:
        detail = it.get("message") or it.get("command") or it.get("title") or it.get("text") or ""
        print("[%s%s] %s" % (t, (" " + it["status"]) if it.get("status") else "", str(detail).strip()))
' <<<"$OUT"
    exit $?
    ;;
prompt)
    TEXT_FILE="$(mktemp "${TMPDIR:-/tmp}/t3code-prompt.XXXXXX")"
    trap 'rm -f "$TEXT_FILE"' EXIT
    if [[ "$2" == "-" ]]; then
        cat > "$TEXT_FILE"            # stdin turn (contract: `-`), never via argv
    else
        printf '%s' "$2" > "$TEXT_FILE"
    fi
    node "$WS_CLIENT" send-turn --thread-id "$THREAD_ID" --text-file "$TEXT_FILE" >/dev/null \
        || { echo "error: t3code prompt: could not deliver a turn to t3code:$THREAD_ID" >&2; exit 1; }
    exit 0
    ;;
kill)
    node "$WS_CLIENT" stop-thread --thread-id "$THREAD_ID" --archive >/dev/null \
        || { echo "error: t3code kill: stop/archive failed for t3code:$THREAD_ID" >&2; exit 1; }
    exit 0
    ;;
esac

# ── spawn ────────────────────────────────────────────────────────────────────
fleet_parse_spawn_args "$@"
CLIENT="$SPAWN_CLIENT" SLUG="$SPAWN_SLUG" TIER="$SPAWN_TIER" SPEC="$SPAWN_SPEC"
REPO="$SPAWN_REPO" BASE="$SPAWN_BASE" BRANCH="$SPAWN_BRANCH"
INSTANCE="$SPAWN_AGENT" MODEL="$SPAWN_MODEL"

# Version-drift guard: warn loudly, never refuse — the desktop app updates
# itself, and a refusal would block every dispatch on an update day.
# bin/t3-bump.sh check is the hard signal.
LIVE_VERSION=""
if PROBE="$(node "$WS_CLIENT" probe 2>/dev/null)"; then
    LIVE_VERSION="$(json_field "$PROBE" serverVersion 2>/dev/null || true)"
fi
if [[ -z "$LIVE_VERSION" && -f "$T3CODE_HOME/userdata/server-runtime.json" ]]; then
    LIVE_VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("serverVersion") or "")' \
        "$T3CODE_HOME/userdata/server-runtime.json" 2>/dev/null || true)"
fi
if [[ -z "$LIVE_VERSION" ]]; then
    echo "WARNING: T3 VERSION UNKNOWN — could not read the server version from $T3_WS_URL or $T3CODE_HOME/userdata/server-runtime.json; pinned t3@${T3_VERSION}. Run bin/t3-bump.sh check. Continuing." >&2
elif [[ "$LIVE_VERSION" != "$T3_VERSION" ]]; then
    {
        echo "WARNING: T3 VERSION DRIFT — server at $T3_WS_URL runs t3@${LIVE_VERSION}, t3/t3.env pins t3@${T3_VERSION}."
        echo "  The WS contract is not stable across versions; this launch may fail or misbehave."
        echo "  Run bin/t3-bump.sh check, then bin/t3-bump.sh to ${LIVE_VERSION} (smoke-tested) on a branch. Continuing."
    } >&2
fi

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
OUT="$(node "$WS_CLIENT" start-turn \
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
THREAD_ID="$(json_field "$RESULT_LINE" threadId)"
WT_PATH="$(json_field "$RESULT_LINE" worktreePath)"
RUN_STATUS="$(json_field "$RESULT_LINE" status)"
RUN_ERROR="$(json_field "$RESULT_LINE" lastError)"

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
if [[ "$RUN_STATUS" == "failed" ]]; then
    echo "LAUNCH DEGRADED: provider run failed after thread creation." >&2
    echo "layer triage: PROVIDER-layer — $RUN_ERROR" >&2
    echo "The thread and worktree exist; the harness never started. Fix the provider instance config on the T3 server, then 'send' a turn to thread $THREAD_ID — do not re-launch." >&2
    exit 1
fi
# `session:` keeps its ledger key; on 0.1.8 the value is the first run's status.
if [[ -n "$RUN_STATUS" ]]; then
    echo "session: $RUN_STATUS"
fi
exit 0
