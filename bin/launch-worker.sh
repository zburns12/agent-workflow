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
#   1. explicit FLEET_BACKEND=t3code|cmux|herdr|rex|mock
#   2. legacy FLEET_CONTROL_PLANE=t3|cmux (t3 -> t3code, cmux -> cmux)
#   3. the app the orchestrator is running in — Rex terminal env (REX_SESSION
#      or REX_BLOCK) -> rex; cmux env (CMUX_WORKSPACE_ID / CMUX_SURFACE_ID) ->
#      cmux; T3 Code env (__CFBundleIdentifier com.t3tools.t3code) -> t3code
#   4. default t3code — when a launch on this default fails, one stderr line
#      says t3code was a default, not a selection, and names FLEET_BACKEND
#      (LYS-737). The note covers driver failures (and the driver-contract
#      check) only: usage errors that exit before the driver runs get none,
#      since the backend choice cannot cause them.
# Rex is checked FIRST of the environment signals. Rex sets REX_BLOCK (the
# pane's ID) in each terminal it opens; Rex 0.1.0-preview.23 does NOT set
# REX_SESSION (LYS-737), which is still honoured when a caller exports it.
# REX_SERVER / REX_BIN_DIR are NOT signals: REX_SERVER is a CLI address anyone
# may export in any shell. Rex terminals take their environment from the Rex
# server, not from the client app. That server can carry stale CMUX_* / T3
# variables (a `rex` CLI call autostarts the local server from whatever shell
# ran it, e.g. a cmux pane), so inside Rex those are the stale ones; the
# reverse — a cmux or T3 terminal carrying REX_BLOCK / REX_SESSION — needs
# cmux or T3 launched from a Rex terminal's own process tree, which a GUI app
# opened from the Dock never is. Rex overwrites REX_BLOCK per terminal, so a
# value in the server's own environment never reaches a pane. LYS-725.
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
#   rex    — the full launch: worktree cut, then the tier's agent CLI started
#            with its pinned model in its own Rex session on this machine's
#            local Rex server, labelled {client}/{slug}; claude workers report
#            working / blocked / done through OSC 7501 status hooks
#            (drivers/rex.sh, drivers/rex-status.sh; pin in drivers/rex.env).
#            Open it from the Rex app's (or iOS app's) session picker.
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
# herdr, the session and permission mode it would use; for rex, the resolved
# rex CLI, server and permission mode) and exits 0 without touching anything
# (for rex it contacts no server; the stale-kit check below only reads).
#
# Stale kit (LYS-728): before the driver runs (and for --plan), this script
# compares the kit checkout it is running from (KIT_ROOT) with its origin's
# default branch and prints ONE stderr warning, `WARNING: FLEET KIT IS STALE`,
# when the remote tip is not contained in the local HEAD — a merged change is
# then not active here (LYS-726: a Rex driver merged on GitHub but not pulled
# made a Rex dispatch fall through to t3code). Plus one `note:` when the kit is
# not on that default branch. It never blocks or changes a launch: stdout and
# the exit code are untouched, and any error in the check is silent (also when
# offline, when KIT_ROOT is not its own git checkout, or there is no origin).
# It changes nothing in the kit: `git ls-remote` for the remote tip (no fetch,
# no ref update), local objects only for the count (GIT_NO_LAZY_FETCH=1, so a
# partial clone never lazily fetches) — when the remote tip has not
# been fetched the count is unknown and the warning says "behind" without a
# number. The lookup is cut off after FLEET_KIT_CHECK_SECS (default 5,
# decimal, 0 disables the check): it runs in its own process group, killed
# whole at the limit or when the launcher is cancelled, with no terminal and
# no credential prompts.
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

# Validated before anything else happens, read as base 10 (08 is 8).
KIT_CHECK_SECS="${FLEET_KIT_CHECK_SECS:-5}"
if [[ ! "$KIT_CHECK_SECS" =~ ^[0-9]{1,3}$ ]]; then
    echo "error: FLEET_KIT_CHECK_SECS must be a whole number of seconds (0-999, 0 disables the stale-kit check), got '$KIT_CHECK_SECS'. Nothing was created." >&2
    exit 2
fi
KIT_CHECK_SECS=$((10#$KIT_CHECK_SECS))

# kit_ls_remote SECS DIR — `git ls-remote --symref origin HEAD` of DIR on
# stdout, bounded: the git process group (git, ssh, remote helpers) gets its
# own session — no controlling terminal, so ssh cannot prompt — and is killed
# whole with SIGKILL on EVERY exit path of the wrapper (macOS has no
# `timeout`; python3 is already a kit dependency): the SECS deadline, a
# SIGTERM / SIGINT / SIGHUP to the wrapper, or the launcher ($$, polled every
# 0.2 s) having died — a launcher killed while ls-remote stalls never leaves
# git or its transport running without a deadline (FOLLOWUP-1 #2). Non-zero
# on timeout, cancellation or any failure.
# shellcheck disable=SC2016
KIT_LS_REMOTE_PY='
import os, signal, subprocess, sys, time
secs, root, watch = int(sys.argv[1]), sys.argv[2], int(sys.argv[3])
cmd = ["git", "-C", root, "-c", "credential.interactive=false", "ls-remote", "--symref", "origin", "HEAD"]
def cancelled(signum, frame):
    raise SystemExit(128 + signum)
for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    signal.signal(sig, cancelled)
p = None
rc = 1
try:
    p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, start_new_session=True)
    deadline = time.monotonic() + secs
    while True:
        left = deadline - time.monotonic()
        if left <= 0:
            rc = 124
            break
        try:
            out, _ = p.communicate(timeout=min(0.2, left))
        except subprocess.TimeoutExpired:
            if watch > 1:
                try:
                    os.kill(watch, 0)
                except ProcessLookupError:
                    rc = 125
                    break
                except OSError:
                    pass
            continue
        if p.returncode == 0:
            sys.stdout.write(out.decode("utf-8", "replace"))
            rc = 0
        break
except OSError:
    rc = 1
finally:
    if p is not None:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            p.stdout.close()
            p.wait(timeout=2)
        except Exception:
            pass
sys.exit(rc)
'
kit_ls_remote() {
    GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never GIT_ASKPASS=false SSH_ASKPASS=false SSH_ASKPASS_REQUIRE=never \
        python3 -c "$KIT_LS_REMOTE_PY" "$1" "$2" "$$" 2>/dev/null
}

# kit_stale_check SECS — the stale-kit warning (header). Its only output is
# the note / warning lines, written to fd 3; returns 0 whatever happens. Call
# it in a subshell with fd 3 on stderr and its own stdout and stderr
# discarded (isolate_git changes the environment; a stray error stays silent).
kit_stale_check() {
    local secs="$1" phys top out def tip head cur behind ahead fix
    [[ "$secs" -gt 0 ]] || return 0
    isolate_git
    phys="$(cd "$KIT_ROOT" 2>/dev/null && pwd -P)" || return 0
    top="$(git -C "$KIT_ROOT" rev-parse --show-toplevel 2>/dev/null)" || return 0
    [[ -n "$top" && "$(cd "$top" 2>/dev/null && pwd -P)" == "$phys" ]] || return 0
    git -C "$KIT_ROOT" config --get remote.origin.url >/dev/null 2>&1 || return 0
    head="$(git -C "$KIT_ROOT" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null)" || return 0
    out="$(kit_ls_remote "$secs" "$KIT_ROOT")" || return 0
    # Every git command from here on is strictly local: in a partial clone,
    # cat-file / merge-base / rev-list on a missing object would otherwise
    # lazily fetch it from the promisor remote — an object-store write during
    # --plan, outside the time bound (FOLLOWUP-1 #1).
    export GIT_NO_LAZY_FETCH=1
    tip="$(awk -F'\t' '$2 == "HEAD" && $1 !~ /^ref: / { print $1; exit }' <<<"$out")"
    [[ "$tip" =~ ^[0-9a-f]{40}$ || "$tip" =~ ^[0-9a-f]{64}$ ]] || return 0
    def="$(awk -F'\t' '$2 == "HEAD" && $1 ~ /^ref: refs\/heads\// { sub(/^ref: refs\/heads\//, "", $1); print $1; exit }' <<<"$out")"
    if [[ -z "$def" ]]; then
        def="$(git -C "$KIT_ROOT" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)" || def=""
        def="${def#origin/}"
    fi
    [[ -n "$def" ]] || def=HEAD
    cur="$(git -C "$KIT_ROOT" symbolic-ref -q --short HEAD 2>/dev/null)" || cur=""
    if [[ "$cur" != "$def" ]]; then
        echo "note: the fleet kit $KIT_ROOT is on ${cur:+branch }${cur:-a detached HEAD}, not origin's default branch $def; checking it against origin/$def." >&3
    fi
    [[ "$tip" != "$head" ]] || return 0
    if git -C "$KIT_ROOT" cat-file -e "${tip}^{commit}" 2>/dev/null; then
        git -C "$KIT_ROOT" merge-base --is-ancestor "$tip" "$head" 2>/dev/null && return 0
        behind="$(git -C "$KIT_ROOT" rev-list --count "$head..$tip" 2>/dev/null)" || return 0
        ahead="$(git -C "$KIT_ROOT" rev-list --count "$tip..$head" 2>/dev/null)" || ahead=0
        [[ "$behind" =~ ^[0-9]+$ && "$behind" -gt 0 ]] || return 0
        behind="is $behind commit(s) behind origin/$def"
        [[ "$ahead" =~ ^[0-9]+$ && "$ahead" -gt 0 ]] && behind="$behind (and has $ahead local commit(s) not on it)"
    else
        behind="is behind origin/$def (commit count unknown: origin's tip is not fetched here)"
    fi
    if [[ -n "$cur" && "$cur" == "$def" ]]; then
        fix="git -C $KIT_ROOT pull --ff-only"
    else
        fix="bring ${cur:-this HEAD} up to date with origin/$def (git -C $KIT_ROOT fetch origin, then merge or rebase), or run the kit from $def"
    fi
    echo "WARNING: FLEET KIT IS STALE — $KIT_ROOT $behind (local ${head:0:12}, origin ${tip:0:12}). A merged change is not active here. Fix: $fix" >&3
    return 0
}

BACKEND_DEFAULTED=0
if [[ -n "${FLEET_BACKEND:-}" ]]; then
    BACKEND_SOURCE="explicit FLEET_BACKEND"
elif [[ -n "${FLEET_CONTROL_PLANE:-}" ]]; then
    case "$FLEET_CONTROL_PLANE" in
        t3)   FLEET_BACKEND=t3code ;;
        cmux) FLEET_BACKEND=cmux ;;
        *)    echo "error: FLEET_CONTROL_PLANE must be 'cmux' or 't3' (got '$FLEET_CONTROL_PLANE'); prefer FLEET_BACKEND=t3code|cmux|herdr|rex|mock" >&2; exit 2 ;;
    esac
    BACKEND_SOURCE="explicit FLEET_CONTROL_PLANE (legacy)"
elif [[ -n "${REX_SESSION:-}" ]]; then
    FLEET_BACKEND=rex; BACKEND_SOURCE="detected Rex environment (REX_SESSION)"
elif [[ -n "${REX_BLOCK:-}" ]]; then
    FLEET_BACKEND=rex; BACKEND_SOURCE="detected Rex environment (REX_BLOCK)"
elif [[ -n "${CMUX_WORKSPACE_ID:-}${CMUX_SURFACE_ID:-}" ]]; then
    FLEET_BACKEND=cmux; BACKEND_SOURCE="detected cmux environment"
elif [[ "${__CFBundleIdentifier:-}" == "com.t3tools.t3code" ]]; then
    FLEET_BACKEND=t3code; BACKEND_SOURCE="detected T3 Code environment"
else
    FLEET_BACKEND=t3code; BACKEND_SOURCE="default (no cmux or T3 environment detected)"
    BACKEND_DEFAULTED=1
fi
# default_backend_note — on a failed launch whose backend came from the final
# default above, ONE stderr line saying so (LYS-737). Adds to the failure
# output; never changes it, stdout or the exit code.
default_backend_note() {
    [[ "$BACKEND_DEFAULTED" == 1 ]] || return 0
    echo "note: backend $FLEET_BACKEND was chosen by DEFAULT, not selected — no FLEET_BACKEND, FLEET_CONTROL_PLANE, Rex, cmux or T3 Code environment was detected. FLEET_BACKEND=<backend> (t3code|cmux|herdr|rex) selects one explicitly. That may explain this failure; any launch with an explicit backend comes only after whatever this failed launch left behind (as printed above) is dealt with." >&2
}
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

# Stale-kit warning (LYS-728): stderr only, before any driver output; never
# changes stdout or the exit code.
( kit_stale_check "$KIT_CHECK_SECS" ) 3>&2 >/dev/null 2>&1 </dev/null || true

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
    if [[ "$FLEET_BACKEND" == "rex" ]]; then
        # Resolution only — no server is contacted.
        echo "rex-bin: $(rex_resolve_bin || echo "NOT FOUND${FLEET_REX_BIN:+ (FLEET_REX_BIN=$FLEET_REX_BIN)}")"
        if [[ -z "${FLEET_REX_SERVER:-}" ]]; then
            echo "rex-server: local (the Rex app's server)"
        elif REX_ADDR="$(rex_server_address 2>/dev/null)"; then
            echo "rex-server: $REX_ADDR"
        else
            echo "rex-server: REFUSED '$FLEET_REX_SERVER' — remote Rex hosts are not supported yet (LYS-725 phase 2); spawn would exit 2"
        fi
        echo "rex-permission-mode: ${FLEET_REX_PERMISSION_MODE:-auto}"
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
[[ $RC -eq 0 ]] || { default_backend_note; exit "$RC"; }

# Contract check: a successful spawn reports a handle owned by this backend
# and the worktree it ended up with.
HANDLE="$(echo "$SPAWN_OUT" | sed -n 's/^handle: //p' | head -1)"
WT_REPORTED="$(echo "$SPAWN_OUT" | sed -n 's/^worktree: //p' | head -1)"
if [[ "$HANDLE" != "${FLEET_BACKEND}:"?* || -z "$WT_REPORTED" ]]; then
    echo "error: driver contract violation — drivers/${FLEET_BACKEND}.sh spawn exited 0 without a '${FLEET_BACKEND}:' handle and a worktree line. Treat as a failed launch; do not re-launch until investigated." >&2
    default_backend_note
    exit 1
fi
