#!/usr/bin/env bash
#
# launch-worker.sh v3 — the only permitted worker launch path (§2 of
# patches/t3-control-plane-migration.md).
#
# This script resolves client / repo / tier / model / branch, then hands the
# launch to a backend driver through the fleet driver contract
# (drivers/_contract.sh — the authoritative definition). It contains no
# backend-specific call; each control plane is one file in drivers/.
#
# Backend selection, in order:
#   1. explicit FLEET_BACKEND=t3code|cmux|herdr|mock
#   2. legacy FLEET_CONTROL_PLANE=t3|cmux (t3 -> t3code, cmux -> cmux)
#   3. the app the orchestrator is running in — cmux env (CMUX_WORKSPACE_ID /
#      CMUX_SURFACE_ID) -> cmux; T3 Code env (__CFBundleIdentifier
#      com.t3tools.t3code) -> t3code
#   4. default t3code
# herdr is never auto-detected: it is selected by FLEET_BACKEND=herdr only.
# Unknown backend or missing driver file -> exit 2.
#   t3code — T3 thread with T3-owned worktree isolation and a hard model pin
#            per tier (drivers/t3code.sh).
#   cmux   — worktree cut, then hands back to the dispatch skill for
#            workspace + pane launch (drivers/cmux.sh).
#   herdr  — the full launch: worktree cut, then the tier's agent CLI started
#            with its pinned model in a pane of the dedicated herdr session
#            ${FLEET_HERDR_SESSION:-fleet} (drivers/herdr.sh; pin in
#            drivers/herdr.env). Attach with `herdr session attach fleet`.
#   mock   — no backend; proves the seam (drivers/mock.sh, bin/fleet-selftest.sh).
# Every real plane gives the same result: isolated worktree on
# agent/{client}-{slug}, pinned model per tier.
#
# stdout (for the orchestrator's ledger): `control-plane:` and `backend:`
# from this script, then the driver's spawn lines — always `handle:` and
# `worktree:` (the path the backend REPORTED, never a computed one), plus
# `thread:`, `branch:`, `base:`, `model:`, `session:`, `next:` as the backend
# provides them. Later operations on the worker go through bin/fleet-ctl.sh
# with the handle.
# --plan prints the resolved plane / backend / repo / tier / model (and, for
# herdr, the session and permission mode it would use) and exits 0 without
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
# Denial protocol (SP-7 v2): on any launch failure the driver prints the
# exact invocation, exit code, and a failure-layer triage (transport / server
# / provider) where its backend has one. The orchestrator records that output
# and STOPS — no alternate launch paths, no direct provider CLI invocation,
# no direct driver invocation, no spec edits.

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../t3/t3.env
source "$KIT_ROOT/t3/t3.env"

# shellcheck source=../drivers/_contract.sh
source "$KIT_ROOT/drivers/_contract.sh"

if [[ -n "${FLEET_BACKEND:-}" ]]; then
    BACKEND_SOURCE="explicit FLEET_BACKEND"
elif [[ -n "${FLEET_CONTROL_PLANE:-}" ]]; then
    case "$FLEET_CONTROL_PLANE" in
        t3)   FLEET_BACKEND=t3code ;;
        cmux) FLEET_BACKEND=cmux ;;
        *)    echo "error: FLEET_CONTROL_PLANE must be 'cmux' or 't3' (got '$FLEET_CONTROL_PLANE'); prefer FLEET_BACKEND=t3code|cmux|herdr|mock" >&2; exit 2 ;;
    esac
    BACKEND_SOURCE="explicit FLEET_CONTROL_PLANE (legacy)"
elif [[ -n "${CMUX_WORKSPACE_ID:-}${CMUX_SURFACE_ID:-}" ]]; then
    FLEET_BACKEND=cmux; BACKEND_SOURCE="detected cmux environment"
elif [[ "${__CFBundleIdentifier:-}" == "com.t3tools.t3code" ]]; then
    FLEET_BACKEND=t3code; BACKEND_SOURCE="detected T3 Code environment"
else
    FLEET_BACKEND=t3code; BACKEND_SOURCE="default (no cmux or T3 environment detected)"
fi
fleet_is_backend "$FLEET_BACKEND" \
    || { echo "error: FLEET_BACKEND must be one of: $FLEET_BACKENDS (got '$FLEET_BACKEND')" >&2; exit 2; }
DRIVER="$KIT_ROOT/drivers/${FLEET_BACKEND}.sh"
[[ -f "$DRIVER" ]] || { echo "error: no driver for backend '$FLEET_BACKEND': $DRIVER missing" >&2; exit 2; }
# `control-plane:` keeps its pre-driver values (t3 / cmux) for ledger readers.
case "$FLEET_BACKEND" in
    t3code) CONTROL_PLANE=t3 ;;
    *)      CONTROL_PLANE="$FLEET_BACKEND" ;;
esac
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
    echo "control-plane: $CONTROL_PLANE ($BACKEND_SOURCE)"
    echo "backend: $FLEET_BACKEND"
    echo "repo: $REPO"
    echo "tier: $TIER -> ${INSTANCE}/${MODEL}"
    echo "branch: agent/${CLIENT}-${SLUG}"
    echo "spec: $SPEC"
    if [[ "$FLEET_BACKEND" == "herdr" ]]; then
        echo "herdr-session: ${FLEET_HERDR_SESSION:-fleet}"
        echo "herdr-permission-mode: ${FLEET_HERDR_PERMISSION_MODE:-auto}"
    fi
    exit 0
fi
[[ -n "$INSTANCE" && -n "$MODEL" ]] || { echo "error: unresolved provider/model pin for tier $TIER" >&2; exit 1; }

BRANCH="agent/${CLIENT}-${SLUG}"

# Hand off to the driver. Its stdout is captured so this script's header
# lines come first; stderr (git output, SP-7 triage) streams through live.
# Whatever the driver printed is emitted even on failure — a spawn that got as
# far as creating a thread must leave its ID in the record.
export FLEET_DRIVER_CALLER=launch-worker
set +e
SPAWN_OUT="$("$DRIVER" spawn \
    --repo "$REPO" --branch "$BRANCH" --base "$BASE" \
    --agent "$INSTANCE" --model "$MODEL" --spec "$SPEC" \
    --client "$CLIENT" --slug "$SLUG" --tier "$TIER")"
RC=$?
set -e

echo "control-plane: $CONTROL_PLANE ($BACKEND_SOURCE)"
echo "backend: $FLEET_BACKEND"
[[ -n "$SPAWN_OUT" ]] && echo "$SPAWN_OUT"
[[ $RC -eq 0 ]] || exit "$RC"

# Contract check: a successful spawn reports a handle owned by this backend
# and the worktree it ended up with.
HANDLE="$(echo "$SPAWN_OUT" | sed -n 's/^handle: //p' | head -1)"
WT_REPORTED="$(echo "$SPAWN_OUT" | sed -n 's/^worktree: //p' | head -1)"
if [[ "$HANDLE" != "${FLEET_BACKEND}:"?* || -z "$WT_REPORTED" ]]; then
    echo "error: driver contract violation — drivers/${FLEET_BACKEND}.sh spawn exited 0 without a '${FLEET_BACKEND}:' handle and a worktree line. Treat as a failed launch; do not re-launch until investigated." >&2
    exit 1
fi
