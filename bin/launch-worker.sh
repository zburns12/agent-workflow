#!/usr/bin/env bash
#
# launch-worker.sh v2 — the only permitted worker launch path (§2 of
# patches/t3-control-plane-migration.md).
#
# Control plane: both cmux and T3 Code are first-class and give the same
# result (isolated worktree on agent/{client}-{slug}, pinned model per tier).
# Selection, in order:
#   1. explicit FLEET_CONTROL_PLANE=t3|cmux
#   2. the app the orchestrator is running in — cmux env (CMUX_WORKSPACE_ID /
#      CMUX_SURFACE_ID) -> cmux; T3 Code env (__CFBundleIdentifier
#      com.t3tools.t3code) -> t3
#   3. default t3
#   cmux — creates the worktree via dispatch.sh and hands back to the dispatch
#          skill for workspace + pane launch (prints the model pin to use).
#   t3   — creates a T3 thread via the direct WS client (t3/ws-client.mjs),
#          with T3-owned worktree isolation (bootstrap.prepareWorktree) and a
#          hard model pin per tier. Emits thread ID + worktree path on stdout
#          for the orchestrator's ledger.
# --plan prints the resolved plane / repo / tier / model and exits 0 without
# touching anything.
#
# Usage:
#   launch-worker.sh \
#     --client <client-slug> \
#     --task-slug <slug> \
#     --tier <T2|T3|X> \
#     --spec <path-to-spec.md> \
#     [--repo <repo_root>]     # defaults from t3/clients.map
#     [--base <branch>]        # defaults to origin's default branch
#
# T0/T1 (pi) stay OUTSIDE this script and outside T3 entirely (§6).
#
# Denial protocol (SP-7 v2): on any t3-path failure this script prints the
# exact invocation, exit code, and a failure-layer triage (transport / server /
# provider). The orchestrator records that output and STOPS — no alternate
# launch paths, no direct provider CLI invocation, no spec edits.

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../t3/t3.env
source "$KIT_ROOT/t3/t3.env"

if [[ -n "${FLEET_CONTROL_PLANE:-}" ]]; then
    PLANE_SOURCE="explicit FLEET_CONTROL_PLANE"
elif [[ -n "${CMUX_WORKSPACE_ID:-}${CMUX_SURFACE_ID:-}" ]]; then
    FLEET_CONTROL_PLANE=cmux; PLANE_SOURCE="detected cmux environment"
elif [[ "${__CFBundleIdentifier:-}" == "com.t3tools.t3code" ]]; then
    FLEET_CONTROL_PLANE=t3; PLANE_SOURCE="detected T3 Code environment"
else
    FLEET_CONTROL_PLANE=t3; PLANE_SOURCE="default (no cmux or T3 environment detected)"
fi
PLAN_ONLY=0

CLIENT="" SLUG="" TIER="" SPEC="" REPO="" BASE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --client)    CLIENT="$2"; shift 2 ;;
        --task-slug) SLUG="$2"; shift 2 ;;
        --tier)      TIER="$2"; shift 2 ;;
        --spec)      SPEC="$2"; shift 2 ;;
        --repo)      REPO="$2"; shift 2 ;;
        --base)      BASE="$2"; shift 2 ;;
        --plan)      PLAN_ONLY=1; shift ;;
        *) echo "error: unknown flag $1" >&2; exit 2 ;;
    esac
done
[[ -n "$CLIENT" && -n "$SLUG" && -n "$TIER" && -n "$SPEC" ]] \
    || { echo "usage: launch-worker.sh --client C --task-slug S --tier T2|T3|X --spec F [--repo R] [--base B]" >&2; exit 2; }
[[ -f "$SPEC" ]] || { echo "error: spec not found: $SPEC" >&2; exit 2; }

# Resolve repo from clients.map when not given.
if [[ -z "$REPO" ]]; then
    REPO="$(awk -v c="$CLIENT" '$1 == c { print $2 }' "$KIT_ROOT/t3/clients.map" | head -1)"
    REPO="${REPO/#\~/$HOME}"
    [[ -n "$REPO" ]] || { echo "error: client '$CLIENT' not in t3/clients.map and no --repo given" >&2; exit 2; }
fi
[[ -d "$REPO/.git" ]] || { echo "error: $REPO is not a git repo root" >&2; exit 2; }

# Tier → provider instance + pinned model (§2.2). No pin, no launch (§2.3).
case "$TIER" in
    T2) INSTANCE="$T3_TIER_T2_INSTANCE"; MODEL="$T3_TIER_T2_MODEL" ;;
    T3) INSTANCE="$T3_TIER_T3_INSTANCE"; MODEL="$T3_TIER_T3_MODEL" ;;
    X)  INSTANCE="$T3_TIER_X_INSTANCE";  MODEL="$T3_TIER_X_MODEL" ;;
    *)  echo "error: tier must be T2, T3, or X (T0/T1 stay on the pi path, outside this script)" >&2; exit 2 ;;
esac

if [[ "$PLAN_ONLY" == 1 ]]; then
    echo "control-plane: $FLEET_CONTROL_PLANE ($PLANE_SOURCE)"
    echo "repo: $REPO"
    echo "tier: $TIER -> ${INSTANCE}/${MODEL}"
    echo "branch: agent/${CLIENT}-${SLUG}"
    echo "spec: $SPEC"
    exit 0
fi
[[ -n "$INSTANCE" && -n "$MODEL" ]] || { echo "error: unresolved provider/model pin for tier $TIER" >&2; exit 1; }

BRANCH="agent/${CLIENT}-${SLUG}"

case "$FLEET_CONTROL_PLANE" in
cmux)
    # v1 path, unchanged: worktree via dispatch.sh; workspace creation and the
    # pane launch remain the dispatch skill's steps 3-4 (cmux CLI + provider
    # CLI with --model pin and the repo's committed permission envelope).
    WT_PATH="$("$KIT_ROOT/bin/dispatch.sh" "$REPO" "$CLIENT" "$SLUG")"
    echo "control-plane: cmux ($PLANE_SOURCE)"
    echo "worktree: $WT_PATH"
    echo "branch: $BRANCH"
    echo "model: $MODEL (pinned — pass it explicitly to the harness CLI)"
    echo "next: per the dispatch skill — copy $SPEC to $WT_PATH/.agent/SPEC.md; cmux workspace ${CLIENT}/${SLUG} at $WT_PATH; launch the tier's harness there with --model $MODEL"
    ;;
t3)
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

    echo "control-plane: t3 ($PLANE_SOURCE)"
    echo "thread: $THREAD_ID"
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
    [[ -n "$SESSION_STATUS" ]] && echo "session: $SESSION_STATUS"
    ;;
*)
    echo "error: FLEET_CONTROL_PLANE must be 'cmux' or 't3' (got '$FLEET_CONTROL_PLANE')" >&2
    exit 2
    ;;
esac
