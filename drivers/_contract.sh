#!/usr/bin/env bash
#
# drivers/_contract.sh — THE fleet driver contract (LYS-697). This comment is
# the authoritative definition; every other doc points here. The file is also
# sourced (never executed) by bin/launch-worker.sh, bin/fleet-ctl.sh and every
# driver for the shared constants and helpers below.
#
# ── What a driver is ─────────────────────────────────────────────────────────
# One backend (control plane) = one file, drivers/<backend>.sh, invoked as
#     drivers/<backend>.sh <operation> [args...]
# Known backends are listed in FLEET_BACKENDS below; adding one means adding
# its file AND its name there (the name is also the handle prefix, and the
# allowlist keeps a config value from ever resolving to an arbitrary path).
#
# ── The five operations ──────────────────────────────────────────────────────
#   spawn  --repo R --branch B [--base BASE] --agent A --model M --spec F
#          --client C --slug S --tier T                       -> handle
#       Start a worker on branch B cut from BASE (empty BASE = the backend's
#       own default-branch rule). A is the agent CLI / provider instance
#       (t3.env's T3_TIER_*_INSTANCE: claudeAgent, codex), M the pinned model.
#       F is the spec file the worker opens with. C/S/T are identity for
#       titles, workspace names and failure reports.
#       WORKTREE OWNERSHIP: spawn cuts (or causes the backend to cut) the
#       worktree and REPORTS the path it ended up with. The caller never
#       pre-cuts it and never computes it — T3 cuts it server-side
#       (bootstrap.prepareWorktree, startFromOrigin), cmux via bin/dispatch.sh,
#       mock via `git worktree add`. The ledger records the reported path only.
#       stdout: `key: value` lines. REQUIRED keys: `handle:` and `worktree:`.
#       Customary: `branch:`, `base:`, `model:`; backend-specific extras are
#       allowed (`thread:`, `session:`, `next:`). launch-worker.sh prints the
#       `control-plane:` and `backend:` lines itself; drivers do not.
#       A spawn that created something but then failed (thread exists, no
#       worktree reported; provider errored) still prints what it has on
#       stdout before exiting non-zero, so the orchestrator can record it.
#   prompt <handle> <text>
#       Deliver one more user turn to the worker. stdout: nothing required.
#       TEXT `-` means "read the turn from stdin": bin/fleet-ctl.sh passes `-`
#       through with stdin still attached (never the text itself as an
#       argument — a large prompt would hit ARG_MAX), and the driver reads
#       stdin. A literal one-character turn "-" cannot be sent this way.
#   state  <handle>                       -> working | blocked | done | dead
#       Exactly one of the four words on stdout, exit 0:
#         working — the default. Anything uncertain or unrecognised maps here.
#         blocked — the backend EXPLICITLY reports the worker waiting on a
#                   human (permission prompt, question). Never guessed.
#         done    — the backend POSITIVELY reports the turn/agent finished.
#                   NEVER inferred from idleness or silence. Still only a
#                   claim: the orchestrator verifies against the filesystem
#                   (SUMMARY.md, git log, gates) before acting on it.
#         dead    — the worker/session no longer exists, or errored out
#                   unrecoverably.
#       bin/fleet-ctl.sh enforces the vocabulary: any other word from a
#       driver is reported as `working` (with a note on stderr).
#   output <handle>
#       What the backend has of the worker's transcript/screen, on stdout.
#   kill   <handle>
#       Stop the worker. Idempotent: killing a dead worker succeeds. It does
#       NOT remove the worktree or branch — that is bin/closeout.sh's job,
#       only after review.
#
# ── Handles ──────────────────────────────────────────────────────────────────
# Opaque string `<backend>:<backend-id>` — `t3code:<threadId>`,
# `cmux:<client>/<slug>`, `herdr:<session>/<paneId>/<terminalId>`,
# `mock:<id>`. The prefix alone selects the driver, so a later call never
# depends on FLEET_BACKEND being set the way it was at spawn. Callers store
# and pass handles verbatim; only the owning driver interprets what follows
# the first colon.
#
# ── Exit codes (every operation) ─────────────────────────────────────────────
#   0  success
#   1  operation failed in the backend (message on stderr)
#   2  usage error: unknown operation, bad flags, malformed/foreign handle,
#      unknown backend, missing driver file
#   3  UNSUPPORTED — this driver does not implement the operation. One line
#      `unsupported: <backend> <op> — <reason>` on stderr, nothing on stdout.
#      A driver never fakes a result for an operation it cannot perform.
#   4  REFUSED — the driver was invoked outside a sanctioned entry point
#
# ── The "only launch path" invariant ─────────────────────────────────────────
# Workers launch ONLY via bin/launch-worker.sh; the four non-spawn operations
# run ONLY via bin/fleet-ctl.sh (which cannot spawn). Mechanism: each entry
# point exports FLEET_DRIVER_CALLER (`launch-worker` / `fleet-ctl`) before
# invoking a driver, and every driver calls fleet_require_caller first:
#   - spawn requires FLEET_DRIVER_CALLER=launch-worker
#   - prompt/state/output/kill accept launch-worker or fleet-ctl
#   - anything else (including unset) -> exit 4 with the reason on stderr.
# This is a guard against accidental direct use (an agent "helpfully" running
# drivers/t3code.sh spawn and skipping tier/model resolution), not a security
# boundary: anyone can set the variable. Setting it by hand is a launch-path
# violation under SP-7 just like calling ws-client.mjs or a provider CLI
# directly.

FLEET_BACKENDS="t3code cmux herdr mock"

FLEET_EXIT_FAILED=1
FLEET_EXIT_USAGE=2
FLEET_EXIT_UNSUPPORTED=3
FLEET_EXIT_REFUSED=4

# fleet_is_backend NAME — true when NAME is in the allowlist.
fleet_is_backend() {
    local b
    for b in $FLEET_BACKENDS; do
        [[ "$1" == "$b" ]] && return 0
    done
    return 1
}

# fleet_require_caller BACKEND OP — the launch-path guard (see above).
fleet_require_caller() {
    local backend="$1" op="$2" caller="${FLEET_DRIVER_CALLER:-}"
    if [[ "$op" == "spawn" ]]; then
        [[ "$caller" == "launch-worker" ]] && return 0
        echo "refused: drivers/${backend}.sh spawn must be invoked by bin/launch-worker.sh (the only launch path); FLEET_DRIVER_CALLER='${caller}'" >&2
        exit "$FLEET_EXIT_REFUSED"
    fi
    [[ "$caller" == "launch-worker" || "$caller" == "fleet-ctl" ]] && return 0
    echo "refused: drivers/${backend}.sh ${op} must be invoked via bin/fleet-ctl.sh, not directly; FLEET_DRIVER_CALLER='${caller}'" >&2
    exit "$FLEET_EXIT_REFUSED"
}

# fleet_unsupported BACKEND OP REASON — the one sanctioned "cannot do that".
fleet_unsupported() {
    echo "unsupported: $1 $2 — $3" >&2
    exit "$FLEET_EXIT_UNSUPPORTED"
}

# fleet_handle_id BACKEND HANDLE — print the id part of a handle owned by
# BACKEND; exit 2 on a missing, foreign or empty-id handle.
fleet_handle_id() {
    local backend="$1" handle="${2:-}"
    if [[ "$handle" != "${backend}:"?* ]]; then
        echo "error: handle '${handle}' does not belong to backend '${backend}' (expected '${backend}:<id>')" >&2
        exit "$FLEET_EXIT_USAGE"
    fi
    echo "${handle#"${backend}":}"
}

# fleet_parse_spawn_args "$@" — parse spawn's flags into SPAWN_REPO,
# SPAWN_BRANCH, SPAWN_BASE, SPAWN_AGENT, SPAWN_MODEL, SPAWN_SPEC,
# SPAWN_CLIENT, SPAWN_SLUG, SPAWN_TIER. Exit 2 on an unknown flag or a
# missing required value (everything except --base).
fleet_parse_spawn_args() {
    SPAWN_REPO="" SPAWN_BRANCH="" SPAWN_BASE="" SPAWN_AGENT="" SPAWN_MODEL=""
    SPAWN_SPEC="" SPAWN_CLIENT="" SPAWN_SLUG="" SPAWN_TIER=""
    while [[ $# -gt 0 ]]; do
        [[ $# -ge 2 ]] || { echo "error: spawn flag $1 needs a value" >&2; exit "$FLEET_EXIT_USAGE"; }
        case "$1" in
            --repo)   SPAWN_REPO="$2" ;;
            --branch) SPAWN_BRANCH="$2" ;;
            --base)   SPAWN_BASE="$2" ;;
            --agent)  SPAWN_AGENT="$2" ;;
            --model)  SPAWN_MODEL="$2" ;;
            --spec)   SPAWN_SPEC="$2" ;;
            --client) SPAWN_CLIENT="$2" ;;
            --slug)   SPAWN_SLUG="$2" ;;
            --tier)   SPAWN_TIER="$2" ;;
            *) echo "error: unknown spawn flag $1" >&2; exit "$FLEET_EXIT_USAGE" ;;
        esac
        shift 2
    done
    if [[ -z "$SPAWN_REPO" || -z "$SPAWN_BRANCH" || -z "$SPAWN_AGENT" || -z "$SPAWN_MODEL" \
          || -z "$SPAWN_SPEC" || -z "$SPAWN_CLIENT" || -z "$SPAWN_SLUG" || -z "$SPAWN_TIER" ]]; then
        echo "usage: spawn --repo R --branch B [--base BASE] --agent A --model M --spec F --client C --slug S --tier T" >&2
        exit "$FLEET_EXIT_USAGE"
    fi
}

# isolate_git — clear every repository-selection variable git honours, so
# `git -C <dir>` really means <dir>. Inherited GIT_DIR / GIT_WORK_TREE (a git
# hook, `git rebase --exec`, a user shell) would otherwise point init / add /
# commit / worktree add at the LIVE repository; -C does not override them.
# The one copy: every driver and bin/dispatch.sh call it before any git
# command. bin/fleet-selftest.sh keeps its own, because it cannot rely on the
# code under test for its own isolation.
isolate_git() {
    local vars
    vars="$(git rev-parse --local-env-vars 2>/dev/null || true)"
    # shellcheck disable=SC2086
    [[ -n "$vars" ]] && unset $vars
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
        GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_NAMESPACE \
        GIT_PREFIX GIT_CONFIG_PARAMETERS
}

# fleet_valid_port VALUE — true when VALUE is a canonical decimal TCP port
# (1-65535, digits only, no leading zero). Callers then compare it
# NUMERICALLY: a string compare lets `03773` past a "not the live port" guard
# while curl still connects to 3773.
fleet_valid_port() {
    [[ "${1:-}" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 ))
}

# herdr_map_state PRESENT STATUS EXPLICIT COMPLETED — the herdr state mapping
# (table and evidence: drivers/herdr.sh). Pure: no herdr call, no environment;
# bin/fleet-selftest.sh feeds it every herdr 0.9.5 status plus unknown/empty.
#   PRESENT    true when the session server answers, the pane exists and still
#              hosts the spawned terminal, and herdr still sees an agent in it
#   STATUS     herdr AgentStatus: idle | working | blocked | done | unknown
#   EXPLICIT   true only when herdr holds full-lifecycle hook authority for the
#              pane (agent get .screen_detection_skipped) — i.e. the status
#              came from the agent's own lifecycle reports, not screen
#              heuristics
#   COMPLETED  true when herdr records that the current idle state ended work
#              (agent get .completion_seq present)
# Prints one contract word.
herdr_map_state() {
    local present="${1:-}" status="${2:-}" explicit="${3:-}" completed="${4:-}"
    if [[ "$present" != "true" ]]; then
        echo dead; return 0
    fi
    case "$status" in
        blocked) echo blocked; return 0 ;;
    esac
    if [[ "$explicit" == "true" ]]; then
        case "$status" in
            done) echo done; return 0 ;;
            idle) if [[ "$completed" == "true" ]]; then echo done; return 0; fi ;;
        esac
    fi
    echo working   # heuristic idle/done, working, unknown, empty, anything else
}

# herdr_agent_name CLIENT SLUG — the herdr agent name for a task: lowercased
# `{client}-{slug}` mapped to herdr's [a-z][a-z0-9_-]{0,31}. A name that would
# exceed 32 characters keeps a 23-character prefix plus `-` and the first 8
# hex of sha256("{client}/{slug}"), so two long slugs sharing a prefix still
# get distinct names. Pure (shasum only).
herdr_agent_name() {
    local name hash
    name="$(printf '%s-%s' "$1" "$2" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9_-' '-')"
    [[ "$name" =~ ^[a-z] ]] || name="w-$name"
    if (( ${#name} > 32 )); then
        hash="$(printf '%s/%s' "$1" "$2" | shasum -a 256 | cut -c1-8)"
        name="${name:0:23}-${hash}"
    fi
    echo "$name"
}
