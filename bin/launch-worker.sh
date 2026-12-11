#!/usr/bin/env bash
#
# launch-worker.sh v3 — the only permitted worker launch path (§2 of
# patches/t3-control-plane-migration.md).
#
# This script resolves client / repo / tier route / branch, then hands the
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
# Route table (LYS-769): --tier is resolved through routing/routes.tsv, one
# row per tier naming harness (agent CLI: claude | codex | pi), provider (who
# receives the task data), model, and where they apply the OpenRouter upstream
# slug and keychain item name. The table is data: it is read field by field,
# never sourced or evaluated, and every field must be plain
# [A-Za-z0-9._/:@+-]. No pin, no launch: EVERY row is validated before any is
# used, and a missing or unreadable table, no row for the tier, a tier on two
# rows, a row without exactly six fields, a harness outside claude|codex|pi,
# a `-` provider or model, a harness/provider pair the harness CLI cannot use
# (route_pair_ok), or upstream/key set when the provider is not openrouter (or
# missing when it is) exits 2, naming the line, before any driver runs. The
# driver's --agent comes from the harness (claude -> claudeAgent, codex ->
# codex, pi -> pi). T3_TIER_X_MODEL in the environment still overrides the X
# model. A route whose harness the backend cannot launch
# (drivers/_contract.sh fleet_backend_harnesses — pi everywhere until LYS-771)
# resolves under --plan (`launchable: no ...`) and exits 2 on a real launch,
# before the driver runs.
#
# Data-class gate (LYS-770): after the route resolves and before the
# launchable check and the driver, bin/fleet-policy.sh (sourced; the one
# implementation, also used by codex-audit.sh) resolves the task's data class
# — the client's row in routing/classes.tsv is the floor, a spec header line
# `- Data class: <class>` may raise it, never lower it — and decides whether
# the route's provider (and, for openrouter, its key) may receive that class
# (routing/providers.tsv). A denied real launch prints one stderr `DENIED:`
# line naming client, class, tier, provider and reason and exits 5 with
# nothing created; a denied --plan prints `eligibility: DENIED (...)` and
# exits 0, like `launchable: no`. A missing or invalid policy table exits 2
# in both modes. The launcher never picks another route by itself: a re-route
# is a new launch through the same gate. Every real decision (allow and deny)
# is appended to the decision log
# ${FLEET_ROUTING_LOG:-$HOME/.local/state/fleet-routing/decisions.log} before
# the driver runs, and a successful spawn adds a `launched` line with the
# worktree; a log that cannot be written refuses the launch (exit 2). --plan
# never writes the log. The driver gets the route and class in its
# environment: FLEET_ROUTE_HARNESS, FLEET_ROUTE_PROVIDER, FLEET_ROUTE_UPSTREAM,
# FLEET_ROUTE_KEY (a keychain item NAME or `-`) and FLEET_DATA_CLASS; its
# spawn arguments are unchanged.
# Orchestrator eligibility (LYS-791): when the environment declares the
# orchestrator (FLEET_ORCHESTRATOR, PI_CODING_AGENT_DIR, CLAUDECODE; see
# bin/fleet-policy.sh fleet_policy_orchestrator), a task class higher than
# that orchestrator's highest class is denied the same way (exit 5, the
# DENIED line, one decision-log line; --plan shows it and exits 0). None
# declared: no check, one stderr `note:` line. An unknown name exits 2.
#
# stdout (for the orchestrator's ledger): `control-plane:` and `backend:`
# from this script, then the route lines `harness:`, `provider:`,
# `route-model:` (suffixed ` (overridden by T3_TIER_X_MODEL)` when the
# override is in effect) and, when the route has them, `upstream:` and
# `key:`; then `data-class: <class> (<client floor | spec header>)` and
# `eligibility: allowed` (or `eligibility: DENIED (<reason>)`); then the
# driver's spawn lines — always `handle:` and
# `worktree:` (the path the backend REPORTED, never a computed one), plus
# `thread:`, `branch:`, `base:`, `model:`, `session:`, `next:` as the backend
# provides them. Later operations on the worker go through bin/fleet-ctl.sh
# with the handle.
# --plan prints the resolved plane / backend / route / repo / tier / model
# (and, for herdr, the session and permission mode it would use; for rex, the
# resolved rex CLI, server and permission mode; last, for a route the backend
# cannot launch yet, `launchable: no (...)`) and exits 0 without touching
# anything (for rex it contacts no server; the stale-kit check below only
# reads).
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
# Task ledger (LYS-789): with --issue LYS-n the launch is recorded in the
# shared task ledger (bin/fleet-task.sh; ${FLEET_TASK_DIR:-$HOME/.local/state/fleet-tasks}).
# The ledger arguments (issue, owner — REX_BLOCK, else --owner — the declared
# FLEET_ACTOR_KIND, the four optional --approval-* values) are validated right
# after the flags, before anything else (exit 2). After the data-class gate
# allows the launch and the route is launchable, and before the driver runs,
# the task is CLAIMED: an open record for the same issue, or for the same
# client and slug, refuses the launch with one stderr `REFUSED:` line and exit
# 6 — no worktree, branch, session or `launched` decision-log line. A ledger
# that cannot be read or written exits 2, also with nothing created. A
# successful spawn completes the record (handle, worktree, branch, base SHA)
# and adds one `ledger:` stdout line after the driver's; a failed spawn never
# abandons it: the record stays open (launch-uncertain) with whatever the
# driver reported, and one stderr `ledger: UNCERTAIN` line says how to
# resolve it. --plan prints `ledger:` lines saying what the claim would do and
# writes nothing. Without --issue the launch is unchanged apart from ONE
# stderr warning line, `ledger: NOT RECORDED — ...`, after a successful spawn,
# saying the task is not in the ledger (a --plan without --issue prints
# nothing new).
# Without --approval-* values one stderr `note:` says no execution-approval
# reference is recorded; nothing is refused on that ground.
#
# Usage:
#   launch-worker.sh \
#     --client <client-slug> \
#     --task-slug <slug> \
#     --tier <T0|T1|T1C|T2|T3|X> \
#     --spec <path-to-spec.md> \
#     [--repo <repo_root>]     # defaults from t3/clients.map
#     [--base <branch>]        # defaults to origin's default branch
#     [--issue <LYS-n>]        # claim a task-ledger record (LYS-789)
#     [--owner <id>]           # ledger owner when REX_BLOCK is not set
#     [--approval-event <linear-event-id> --approval-by <approver>
#      --approval-time <YYYY-MM-DDTHH:MM:SSZ> --approval-scope <scope-hash>]
#                              # an execution-approval REFERENCE, stored, not checked
#
# T0/T1 (harness pi) resolve here but do not launch until a backend lists pi
# in fleet_backend_harnesses (LYS-771); pi-orchestrator.sh is not this path.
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
ISSUE="" LEDGER_SET=0 LEDGER_OPTS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --client)    CLIENT="$2"; shift 2 ;;
        --task-slug) SLUG="$2"; shift 2 ;;
        --tier)      TIER="$2"; shift 2 ;;
        --spec)      SPEC="$2"; shift 2 ;;
        --repo)      REPO="$2"; shift 2 ;;
        --base)      BASE="$2"; shift 2 ;;
        --plan)      PLAN_ONLY=1; shift ;;
        --issue)     [[ $# -ge 2 ]] || { echo "error: --issue needs a value" >&2; exit 2; }
                     ISSUE="$2"; LEDGER_SET=1; shift 2 ;;
        --owner | --approval-event | --approval-by | --approval-time | --approval-scope)
                     [[ $# -ge 2 ]] || { echo "error: $1 needs a value" >&2; exit 2; }
                     LEDGER_OPTS+=("$1" "$2"); shift 2 ;;
        *) echo "error: unknown flag $1" >&2; exit 2 ;;
    esac
done
[[ -n "$CLIENT" && -n "$SLUG" && -n "$TIER" && -n "$SPEC" ]] \
    || { echo "usage: launch-worker.sh --client C --task-slug S --tier T0|T1|T1C|T2|T3|X --spec F [--repo R] [--base B] [--issue LYS-n [--owner ID] [--approval-event E --approval-by A --approval-time T --approval-scope H]]" >&2; exit 2; }
[[ -f "$SPEC" ]] || { echo "error: spec not found: $SPEC" >&2; exit 2; }

# Task ledger (LYS-789; header): the ledger arguments are validated now, before
# anything is decided, logged or created. No claim happens here.
TASK_LEDGER="$KIT_ROOT/bin/fleet-task.sh"
TASK_NAME="${CLIENT}/${SLUG}"
if [[ "$LEDGER_SET" == 1 ]]; then
    [[ -f "$TASK_LEDGER" && -x "$TASK_LEDGER" ]] \
        || { echo "error: --issue given but the task ledger $TASK_LEDGER is missing or not executable. Nothing was created." >&2; exit 2; }
    # ${arr[@]+...}: bash 3.2 treats an empty array as unset under set -u.
    "$TASK_LEDGER" claim --check --client "$CLIENT" --slug "$SLUG" --issue "$ISSUE" ${LEDGER_OPTS[@]+"${LEDGER_OPTS[@]}"} \
        || { echo "error: the task-ledger arguments were not accepted (above). Nothing was created." >&2; exit 2; }
elif [[ ${#LEDGER_OPTS[@]} -gt 0 ]]; then
    echo "error: --owner and --approval-* belong to a ledger claim and need --issue LYS-n. Nothing was created." >&2
    exit 2
fi
# ledger_claim_args — the claim arguments once the route and class are known.
ledger_claim_args() {
    LEDGER_ARGS=(--client "$CLIENT" --slug "$SLUG" --issue "$ISSUE" --class "$FP_CLASS" --tier "$TIER"
        --harness "$HARNESS" --provider "$PROVIDER" --model "$MODEL" --branch "agent/${CLIENT}-${SLUG}"
        ${LEDGER_OPTS[@]+"${LEDGER_OPTS[@]}"})
}
# ledger_owner_args — --owner for the completion calls, when one was given.
ledger_owner_args() {
    local i
    LEDGER_OWNER=()
    for ((i = 0; i < ${#LEDGER_OPTS[@]}; i += 2)); do
        [[ "${LEDGER_OPTS[$i]}" == --owner ]] && LEDGER_OWNER=(--owner "${LEDGER_OPTS[$((i + 1))]}")
    done
    return 0
}
# ledger_not_in — the ONE warning of a launch without --issue.
ledger_not_in() {
    echo "ledger: NOT RECORDED — task $(fp_clean "$TASK_NAME") is not in the task ledger (no --issue LYS-n): nothing stops a second dispatch of it, and no other orchestrator can pick it up from disk." >&2
}

# Resolve repo from clients.map when not given.
if [[ -z "$REPO" ]]; then
    REPO="$(awk -v c="$CLIENT" '$1 == c { print $2 }' "$KIT_ROOT/t3/clients.map" | head -1)"
    REPO="${REPO/#\~/$HOME}"
    [[ -n "$REPO" ]] || { echo "error: client '$CLIENT' not in t3/clients.map and no --repo given" >&2; exit 2; }
fi
[[ -d "$REPO/.git" ]] || { echo "error: $REPO is not a git repo root" >&2; exit 2; }

# Tier -> route (routing/routes.tsv, LYS-769). No pin, no launch: every
# failure below exits 2 before anything is created or any driver runs.
ROUTES="$KIT_ROOT/routing/routes.tsv"
route_fail() { echo "error: route for tier '$TIER': $1 — no pin, no launch. Nothing was created." >&2; exit 2; }
[[ "$TIER" =~ ^[A-Za-z0-9_-]{1,16}$ ]] || route_fail "tier must be a route-table tier name such as T0|T1|T2|T3|X"
[[ -f "$ROUTES" && -r "$ROUTES" ]] || route_fail "route table $ROUTES is missing or unreadable"
# route_pair_ok HARNESS PROVIDER — THE harness/provider pair table. It states
# what each harness CLI actually sends the task to: `claude` talks only to
# Anthropic, `codex` only to OpenAI, `pi` to OpenRouter or a local LM Studio.
# A row naming any other provider would print a label the CLI does not honour
# (LYS-770 decides data eligibility from that label), so it is refused.
route_pair_ok() {
    case "$1/$2" in
        claude/anthropic)            return 0 ;;
        codex/openai)                return 0 ;;
        pi/openrouter | pi/lmstudio) return 0 ;;
        *)                           return 1 ;;
    esac
}
# route_row_check — validate ROUTE_FIELDS (one data row, line ROUTE_LINENO);
# route_fail on the first problem. Fields are only compared, never expanded.
route_row_check() {
    local f where="$ROUTES line $ROUTE_LINENO"
    [[ "${#ROUTE_FIELDS[@]}" -eq 6 ]] \
        || route_fail "$where has ${#ROUTE_FIELDS[@]} fields, not exactly six (tier harness provider model upstream key)"
    for f in "${ROUTE_FIELDS[@]}"; do
        [[ "$f" =~ ^[A-Za-z0-9._/:@+-]+$ ]] || route_fail "$where has a field with characters outside [A-Za-z0-9._/:@+-]"
    done
    [[ "${ROUTE_FIELDS[0]}" =~ ^[A-Za-z0-9_-]{1,16}$ ]] || route_fail "$where: tier name must match [A-Za-z0-9_-]{1,16}"
    case "${ROUTE_FIELDS[1]}" in
        claude | codex | pi) ;;
        *) route_fail "$where: harness '${ROUTE_FIELDS[1]}' is not one of claude|codex|pi" ;;
    esac
    [[ "${ROUTE_FIELDS[2]}" != "-" ]] || route_fail "$where: provider is '-'"
    [[ "${ROUTE_FIELDS[3]}" != "-" ]] || route_fail "$where: model is empty or '-'"
    route_pair_ok "${ROUTE_FIELDS[1]}" "${ROUTE_FIELDS[2]}" \
        || route_fail "$where: harness '${ROUTE_FIELDS[1]}' cannot use provider '${ROUTE_FIELDS[2]}' (claude: anthropic; codex: openai; pi: openrouter|lmstudio)"
    if [[ "${ROUTE_FIELDS[2]}" == openrouter ]]; then
        [[ "${ROUTE_FIELDS[4]}" != "-" && "${ROUTE_FIELDS[5]}" != "-" ]] \
            || route_fail "$where: provider openrouter needs both an upstream and a key (neither may be '-')"
    else
        [[ "${ROUTE_FIELDS[4]}" == "-" && "${ROUTE_FIELDS[5]}" == "-" ]] \
            || route_fail "$where: provider '${ROUTE_FIELDS[2]}' takes no upstream or key (both must be '-')"
    fi
    [[ " $ROUTE_SEEN " != *" ${ROUTE_FIELDS[0]}="* ]] \
        || route_fail "$where: tier '${ROUTE_FIELDS[0]}' appears twice (exactly one row per tier)"
    ROUTE_SEEN="$ROUTE_SEEN ${ROUTE_FIELDS[0]}=$ROUTE_LINENO"
}
# Every data row is validated before any is used: one bad row anywhere blocks
# every launch and every --plan. Parsed, never sourced: `read -a` splits on
# whitespace with no expansion of any kind.
ROUTE=() ROUTE_LINENO=0 ROUTE_SEEN=""
while IFS= read -r ROUTE_LINE || [[ -n "$ROUTE_LINE" ]]; do
    ROUTE_LINENO=$((ROUTE_LINENO + 1))
    ROUTE_LINE="${ROUTE_LINE%$'\r'}"
    [[ "$ROUTE_LINE" =~ ^[[:space:]]*(#|$) ]] && continue
    read -r -a ROUTE_FIELDS <<<"$ROUTE_LINE"
    route_row_check
    if [[ "${ROUTE_FIELDS[0]}" == "$TIER" ]]; then ROUTE=("${ROUTE_FIELDS[@]}"); fi
done < "$ROUTES" || route_fail "route table $ROUTES could not be read"
[[ "${#ROUTE[@]}" -eq 6 ]] || route_fail "no row for this tier in $ROUTES"
HARNESS="${ROUTE[1]}" PROVIDER="${ROUTE[2]}" MODEL="${ROUTE[3]}" UPSTREAM="${ROUTE[4]}" KEY_NAME="${ROUTE[5]}"
case "$HARNESS" in
    claude) INSTANCE=claudeAgent ;;
    codex)  INSTANCE=codex ;;
    pi)     INSTANCE=pi ;;
esac
# The X model override (kept from t3/t3.env's T3_TIER_X_MODEL default): read
# from the environment only, X only, marked in the output.
ROUTE_MODEL_NOTE=""
if [[ "$TIER" == "X" && -n "${T3_TIER_X_MODEL:-}" ]]; then
    [[ "$T3_TIER_X_MODEL" =~ ^[A-Za-z0-9._/:@+-]+$ ]] \
        || route_fail "T3_TIER_X_MODEL has characters outside [A-Za-z0-9._/:@+-]"
    MODEL="$T3_TIER_X_MODEL"
    ROUTE_MODEL_NOTE=" (overridden by T3_TIER_X_MODEL)"
fi
# Can this backend launch the route's harness? (drivers/_contract.sh)
LAUNCHABLE=0
for ROUTE_FIELD in $(fleet_backend_harnesses "$FLEET_BACKEND"); do
    [[ "$ROUTE_FIELD" == "$HARNESS" ]] && LAUNCHABLE=1
done
# print_route — the route lines, right after `backend:`.
print_route() {
    echo "harness: $HARNESS"
    echo "provider: $PROVIDER"
    echo "route-model: ${MODEL}${ROUTE_MODEL_NOTE}"
    [[ "$UPSTREAM" == "-" ]] || echo "upstream: $UPSTREAM"
    [[ "$KEY_NAME" == "-" ]] || echo "key: $KEY_NAME"
}
NOT_LAUNCHABLE="backend $FLEET_BACKEND has no $HARNESS harness yet, LYS-771"

# Data-class gate (LYS-770): decided here, before the launchable check and
# before anything is created. A table error exits 2 with one error line from
# the policy (launch and --plan alike); a denial is reported below.
POLICY="$KIT_ROOT/bin/fleet-policy.sh"
[[ -f "$POLICY" && -r "$POLICY" ]] \
    || { echo "error: data-class policy $POLICY is missing or unreadable — fail closed, no decision. Nothing was created." >&2; exit 2; }
# shellcheck source=fleet-policy.sh
source "$POLICY"
POLICY_RC=0
fleet_policy_decide "$CLIENT" "$SPEC" "" "$PROVIDER" "$KEY_NAME" || POLICY_RC=$?
[[ $POLICY_RC -eq 0 || $POLICY_RC -eq 5 ]] || exit 2
# Orchestrator eligibility (LYS-791): the orchestrator that launches reads the
# spec, so a class higher than its highest class (routing/orchestrators.tsv ->
# routing/providers.tsv) is denied like a provider denial. Which orchestrator
# is DECLARED by the environment (fleet_policy_orchestrator); none declared
# (a plain terminal) is no check and one note; an unknown name exits 2.
ORCH_RC=0
fleet_policy_orchestrator || ORCH_RC=$?
if [[ $ORCH_RC -eq 0 ]]; then
    if [[ "$FP_DECISION" == allowed ]]; then
        POLICY_RC=0
        fleet_policy_decide_orchestrator "$FP_CLASS" "$FP_SOURCE" || POLICY_RC=$?
        [[ $POLICY_RC -eq 0 || $POLICY_RC -eq 5 ]] || exit 2
    fi
elif [[ $ORCH_RC -eq 5 ]]; then
    echo "note: no orchestrator declared (FLEET_ORCHESTRATOR, PI_CODING_AGENT_DIR, CLAUDECODE unset): the orchestrator data-class check is skipped." >&2
else
    exit 2
fi

# Stale-kit warning (LYS-728): stderr only, before any driver output; never
# changes stdout or the exit code.
( kit_stale_check "$KIT_CHECK_SECS" ) 3>&2 >/dev/null 2>&1 </dev/null || true

if [[ "$PLAN_ONLY" == 1 ]]; then
    echo "control-plane: $CONTROL_PLANE ($BACKEND_SOURCE)"
    echo "backend: $FLEET_BACKEND"
    print_route
    fleet_policy_print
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
    [[ "$LAUNCHABLE" == 1 ]] || echo "launchable: no ($NOT_LAUNCHABLE)"
    # Task ledger: what the claim would do; nothing is written.
    # Without --issue --plan prints nothing new (the warning is the launch's).
    if [[ "$LEDGER_SET" != 1 ]]; then
        :
    elif [[ "$FP_DECISION" != allowed ]]; then
        echo "ledger: no claim (eligibility denied)"
    elif [[ "$LAUNCHABLE" != 1 ]]; then
        echo "ledger: no claim (not launchable)"
    else
        ledger_claim_args
        LEDGER_RC=0
        "$TASK_LEDGER" claim --dry-run "${LEDGER_ARGS[@]}" || LEDGER_RC=$?
        [[ $LEDGER_RC -eq 0 || $LEDGER_RC -eq 4 ]] || exit 2
    fi
    exit 0
fi
# Every real decision is logged before anything else happens; an unwritable
# log refuses the launch (an unrecorded decision is not auditable).
fleet_policy_log decision "$CLIENT" "$SLUG" "$FP_CLASS" "$FP_SOURCE" "$TIER" "$HARNESS" "$PROVIDER" "$KEY_NAME" "$MODEL" \
    "$FP_DECISION" "${FP_REASON:--}" - || { echo "error: the decision was not recorded, so tier $TIER is not launched. Nothing was created." >&2; exit 2; }
if [[ "$FP_DECISION" != allowed ]]; then
    echo "control-plane: $CONTROL_PLANE ($BACKEND_SOURCE)"
    echo "backend: $FLEET_BACKEND"
    print_route
    fleet_policy_print
    echo "DENIED: client $(fp_clean "$CLIENT"), class $FP_CLASS ($FP_SOURCE), tier $TIER, provider $PROVIDER (key $KEY_NAME): $FP_REASON. Nothing was created. Relaunch only on a route eligible for this class; never lower the class or edit the policy tables to get a launch through." >&2
    exit 5
fi
[[ "$LAUNCHABLE" == 1 ]] || { echo "error: tier $TIER routes to harness $HARNESS: $NOT_LAUNCHABLE. Nothing was created." >&2; exit 2; }
[[ -n "$INSTANCE" && -n "$MODEL" ]] || { echo "error: unresolved provider/model pin for tier $TIER" >&2; exit 1; }

# Task ledger (LYS-789): claim now — the gate allowed the launch and the route
# is launchable — before the driver runs. A refusal creates nothing.
if [[ "$LEDGER_SET" == 1 ]]; then
    ledger_claim_args
    LEDGER_RC=0
    LEDGER_ERR="$("$TASK_LEDGER" claim "${LEDGER_ARGS[@]}" 2>&1 >/dev/null)" || LEDGER_RC=$?
    if [[ $LEDGER_RC -eq 4 ]]; then
        echo "REFUSED: launch of $(fp_clean "$TASK_NAME") (issue $ISSUE): ${LEDGER_ERR#REFUSED: } Nothing was created: no worktree, branch or session." >&2
        exit 6
    fi
    if [[ $LEDGER_RC -ne 0 ]]; then
        [[ -n "$LEDGER_ERR" ]] && printf '%s\n' "$LEDGER_ERR" >&2
        echo "error: the task-ledger claim failed (exit $LEDGER_RC), so tier $TIER is not launched. Nothing was created." >&2
        exit 2
    fi
    if [[ " ${LEDGER_OPTS[*]-} " != *" --approval-event "* ]]; then
        echo "note: no execution-approval reference is recorded for $(fp_clean "$TASK_NAME") (--approval-event/-by/-time/-scope); nothing is refused on that ground." >&2
    fi
    ledger_owner_args
fi
# ledger_failed REASON — after ANY failed spawn or contract violation
# (FOLLOWUP-2 #1, fail safe): a worker may exist even when the driver printed
# nothing, so the record is never abandoned automatically. launch-uncertain
# records whatever handle / worktree / branch the driver reported (or none),
# keeps the record OPEN in dispatched (new launches of the issue stay
# refused) and one stderr line tells the owner how to resolve it. Never
# changes the exit code or the driver output already printed.
ledger_failed() {
    [[ "$LEDGER_SET" == 1 ]] || return 0
    local h w b args t found
    h="$(sed -n 's/^handle: //p' <<<"$SPAWN_OUT" | head -1)"
    w="$(sed -n 's/^worktree: //p' <<<"$SPAWN_OUT" | head -1)"
    b="$(sed -n 's/^branch: //p' <<<"$SPAWN_OUT" | head -1)"
    t="$(fp_clean "$TASK_NAME")"
    args=(--reason "$1")
    [[ -n "$h" ]] && args+=(--handle "$h")
    [[ -n "$w" ]] && args+=(--worktree "$w")
    [[ -n "$b" ]] && args+=(--branch "$b")
    if [[ -n "$h$w" ]]; then
        found="the driver reported ${h:+handle $(fp_clean "$h")}${h:+${w:+ and }}${w:+worktree $(fp_clean "$w")}"
    else
        found="the driver reported no handle or worktree, but a worker may still have started"
    fi
    if "$TASK_LEDGER" launch-uncertain "$TASK_NAME" "${args[@]}" ${LEDGER_OWNER[@]+"${LEDGER_OWNER[@]}"} >/dev/null; then
        echo "ledger: UNCERTAIN — $t stays OPEN (dispatched) after the failed spawn: $found. Resolve it: check what exists (the driver output above, git -C $(fp_clean "$REPO") worktree list, the $FLEET_BACKEND session list), ${h:+run bin/fleet-ctl.sh kill $(fp_clean "$h"), }kill and close out anything found (bin/closeout.sh $(fp_clean "$REPO") $(fp_clean "$CLIENT") $(fp_clean "$SLUG")), then bin/fleet-task.sh phase $t abandoned." >&2
    else
        echo "warning: the ledger record for $t was not updated after the failed spawn ($found); it stays dispatched — check for a worker and close it out before bin/fleet-task.sh phase $t abandoned." >&2
    fi
    return 0
}

BRANCH="agent/${CLIENT}-${SLUG}"

# Hand off to the driver. Its stdout is captured so this script's header
# lines come first; stderr (git output, SP-7 triage) streams through live.
# Whatever the driver printed is emitted even on failure — a spawn that got as
# far as creating a thread must leave its ID in the record.
export FLEET_DRIVER_CALLER=launch-worker
# The route and the decided class, for the driver (shared contract with
# drivers/rex.sh, LYS-771). FLEET_ROUTE_KEY is a keychain item NAME, never a key.
export FLEET_ROUTE_HARNESS="$HARNESS" FLEET_ROUTE_PROVIDER="$PROVIDER" FLEET_ROUTE_UPSTREAM="$UPSTREAM" \
    FLEET_ROUTE_KEY="$KEY_NAME" FLEET_DATA_CLASS="$FP_CLASS"
set +e
SPAWN_OUT="$("$DRIVER" spawn \
    --repo "$REPO" --branch "$BRANCH" --base "$BASE" \
    --agent "$INSTANCE" --model "$MODEL" --spec "$SPEC" \
    --client "$CLIENT" --slug "$SLUG" --tier "$TIER")"
RC=$?
set -e

echo "control-plane: $CONTROL_PLANE ($BACKEND_SOURCE)"
echo "backend: $FLEET_BACKEND"
print_route
fleet_policy_print
[[ -n "$SPAWN_OUT" ]] && echo "$SPAWN_OUT"
[[ $RC -eq 0 ]] || { ledger_failed "drivers/${FLEET_BACKEND}.sh spawn exited $RC"; default_backend_note; exit "$RC"; }

# Contract check: a successful spawn reports a handle owned by this backend
# and the worktree it ended up with.
HANDLE="$(echo "$SPAWN_OUT" | sed -n 's/^handle: //p' | head -1)"
WT_REPORTED="$(echo "$SPAWN_OUT" | sed -n 's/^worktree: //p' | head -1)"
if [[ "$HANDLE" != "${FLEET_BACKEND}:"?* || -z "$WT_REPORTED" ]]; then
    echo "error: driver contract violation — drivers/${FLEET_BACKEND}.sh spawn exited 0 without a '${FLEET_BACKEND}:' handle and a worktree line. Treat as a failed launch; do not re-launch until investigated." >&2
    ledger_failed "driver contract violation: drivers/${FLEET_BACKEND}.sh spawn gave no handle or worktree"
    default_backend_note
    exit 1
fi
# The launched record: what bin/codex-audit.sh reads to find this worktree's
# class. The worker exists now, so a failure here warns and does not fail the
# launch (a re-launch would be a second worker).
fleet_policy_log launched "$CLIENT" "$SLUG" "$FP_CLASS" "$FP_SOURCE" "$TIER" "$HARNESS" "$PROVIDER" "$KEY_NAME" "$MODEL" \
    "$FP_DECISION" - "$WT_REPORTED" \
    || echo "warning: the 'launched' record for $WT_REPORTED was not written; bin/codex-audit.sh will need --data-class $FP_CLASS for this worktree." >&2
# Task ledger: complete the claimed record. The worker exists now, so a failure
# here warns and does not fail the launch (a re-launch would be a second worker).
if [[ "$LEDGER_SET" == 1 ]]; then
    BR_REPORTED="$(echo "$SPAWN_OUT" | sed -n 's/^branch: //p' | head -1)"
    # The base the worktree was CUT from, never its HEAD (the worker may have
    # committed already). First choice: the oldest reflog entry of the new
    # branch — its creation point, from the branch's own history (FOLLOWUP-2
    # #2). Fallback, only when the reflog cannot be read: the driver's
    # `base: <ref> @ <sha>` line (resolved from a ref after the cut, so a
    # concurrent fetch can move it; a short SHA is expanded in the worktree).
    # Both present and different: the reflog value is stored and the event
    # notes the disagreement. Neither: `-`.
    BASE_REFLOG="$( (isolate_git; git -C "$WT_REPORTED" reflog show --format=%H "refs/heads/${BR_REPORTED:-$BRANCH}") 2>/dev/null | tail -1)" || BASE_REFLOG=""
    [[ "$BASE_REFLOG" =~ ^[0-9a-f]{40,64}$ ]] || BASE_REFLOG=""
    BASE_LINE_SHA="$(sed -n 's/^base: .* @ \([0-9a-f]\{7,64\}\)$/\1/p' <<<"$SPAWN_OUT" | head -1)"
    if [[ -n "$BASE_LINE_SHA" ]]; then
        BASE_LINE_SHA="$( (isolate_git; git -C "$WT_REPORTED" rev-parse -q --verify "${BASE_LINE_SHA}^{commit}") 2>/dev/null)" || BASE_LINE_SHA=""
    fi
    [[ "$BASE_LINE_SHA" =~ ^[0-9a-f]{40,64}$ ]] || BASE_LINE_SHA=""
    BASE_SHA="${BASE_REFLOG:-${BASE_LINE_SHA:--}}"
    BASE_NOTE=()
    if [[ -n "$BASE_REFLOG" && -n "$BASE_LINE_SHA" && "$BASE_REFLOG" != "$BASE_LINE_SHA" ]]; then
        BASE_NOTE=(--note "base disagreement: the driver's base line names $BASE_LINE_SHA; stored the branch's creation commit from its reflog")
    elif [[ -z "$BASE_REFLOG" && -n "$BASE_LINE_SHA" ]]; then
        BASE_NOTE=(--note "base from the driver's base line (the branch reflog could not be read)")
    fi
    "$TASK_LEDGER" launched "$TASK_NAME" --handle "$HANDLE" --worktree "$WT_REPORTED" --branch "${BR_REPORTED:-$BRANCH}" \
        --base "$BASE_SHA" ${BASE_NOTE[@]+"${BASE_NOTE[@]}"} ${LEDGER_OWNER[@]+"${LEDGER_OWNER[@]}"} \
        || echo "warning: the ledger record for $(fp_clean "$TASK_NAME") was not completed (above); it stays dispatched without the handle $HANDLE. Check it with bin/fleet-task.sh show $(fp_clean "$TASK_NAME")." >&2
else
    ledger_not_in
fi
