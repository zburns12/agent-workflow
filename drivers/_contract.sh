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
#       own default-branch rule). A is the agent CLI / provider instance,
#       derived from the tier's harness in routing/routes.tsv (claude ->
#       claudeAgent, codex -> codex, pi -> pi), M the route's pinned model.
#       `--agent pi` (rex only, LYS-771) also needs the route in the
#       environment from bin/launch-worker.sh: FLEET_ROUTE_HARNESS,
#       FLEET_ROUTE_PROVIDER, FLEET_ROUTE_UPSTREAM, FLEET_ROUTE_KEY (a keychain
#       item NAME, never a key) and FLEET_DATA_CLASS; drivers/rex.sh refuses a
#       pi spawn (exit 2, nothing created) unless all five are consistent.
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
#   blockinfo <handle> / retry <handle> [--check]   (optional, LYS-794)
#       Only drivers/rex.sh implements them (contract and pattern lists
#       there); bin/fleet-ctl.sh answers exit 3 for every other backend
#       without invoking its driver.
#   kill   <handle>
#       Stop the worker. Idempotent: killing a dead worker succeeds. It does
#       NOT remove the worktree or branch — that is bin/closeout.sh's job,
#       only after review.
#
# ── Handles ──────────────────────────────────────────────────────────────────
# Opaque string `<backend>:<backend-id>` — `t3code:<threadId>`,
# `cmux:<client>/<slug>`, `herdr:<session>/<paneId>/<terminalId>`,
# `rex:<sessionUuid>/<blockUuid>/<pid>[@unix://<socket>]`, `mock:<id>`. The prefix alone selects the driver, so a later call never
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
#
# ── Grok Bot / Cursor cloud agents are not a backend ─────────────────────────
# grokbot/ is the phone path: Grok Bot writes the spec and a Cursor cloud
# agent implements it on an ephemeral VM, pushes agent/{client}-{slug}, and
# opens a draft PR (grokbot/workflow.yaml, grokbot/cloud-worker-prompt.md).
# It is deliberately absent from FLEET_BACKENDS. A drivers/cloud.sh no-op
# would still be reached through bin/launch-worker.sh, which demands a local
# repo and a spec file and then expects a worktree path — the wrong door.
# Do not add "cloud" here unless a real local driver can honour spawn.

FLEET_BACKENDS="t3code cmux herdr rex mock"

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

# fleet_backend_harnesses BACKEND — the harnesses (routing/routes.tsv) this
# backend can launch, space-separated; exit 1 for an unknown backend.
# bin/launch-worker.sh refuses a route whose harness is not listed here. The
# one place to switch a harness on for a backend (Pi: LYS-771).
fleet_backend_harnesses() {
    case "${1:-}" in
        t3code) echo "claude codex" ;;
        cmux)   echo "claude codex" ;;
        herdr)  echo "claude codex" ;;
        rex)    echo "claude codex pi" ;;
        mock)   echo "claude codex" ;;
        *)      return 1 ;;
    esac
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

# ── Rex (LYS-725) — shared, testable pieces of drivers/rex.sh ────────────────
# The app-bundle CLI on the MacBook: `rex` is on PATH only inside a Rex
# terminal. FLEET_REX_APP_BIN overrides the path (bin/fleet-selftest.sh).
REX_APP_BIN_DEFAULT="/Applications/Rex Beta.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"

# rex_resolve_bin — print the rex CLI to use, the ONE resolution rule:
# FLEET_REX_BIN if set (it must be executable; there is no fallback from a
# set-but-wrong value), else `rex` on PATH, else the app-bundle path.
# Returns 1 (prints nothing) when none is usable.
rex_resolve_bin() {
    local b
    if [[ -n "${FLEET_REX_BIN:-}" ]]; then
        [[ -f "$FLEET_REX_BIN" && -x "$FLEET_REX_BIN" ]] || return 1
        echo "$FLEET_REX_BIN"; return 0
    fi
    if b="$(command -v rex 2>/dev/null)" && [[ -n "$b" ]]; then
        echo "$b"; return 0
    fi
    b="${FLEET_REX_APP_BIN:-$REX_APP_BIN_DEFAULT}"
    [[ -f "$b" && -x "$b" ]] || return 1
    echo "$b"
}

# rex_server_address — validate FLEET_REX_SERVER and print the address every
# rex call passes with -S. Empty (the default) = the machine's LOCAL Rex server
# (rex's own default socket; REX_SERVER is never consulted). A `unix://` socket
# address is accepted (private servers: tests, development). Anything else — a
# host label (forge, NUC), an http(s)/tcp/tailnet address — is refused in phase 1:
# the worktree is cut on THIS machine, so a worker on another host could not
# see it. Returns 2 with the reason on stderr.
rex_server_address() {
    local v="${FLEET_REX_SERVER:-}"
    [[ -z "$v" ]] && return 0
    if [[ "$v" =~ ^unix:///[A-Za-z0-9._/%~+-]+$ ]]; then
        echo "$v"; return 0
    fi
    if [[ "$v" == unix://* ]]; then
        echo "error: FLEET_REX_SERVER '$v' is not a usable unix socket address (unix:///absolute/path, characters A-Z a-z 0-9 . _ / % ~ + -; percent-encode a space as %20)" >&2
        return 2
    fi
    echo "error: FLEET_REX_SERVER '$v': remote Rex hosts are not supported yet (LYS-725 phase 2) — the worktree is cut on this machine. Unset it to use the local Rex server, or give a unix:// socket address." >&2
    return 2
}

# rex_session_label CLIENT SLUG — the Rex session label for a task:
# `{client}/{slug}` with every byte outside [A-Za-z0-9._/-] mapped to `-`
# (Rex accepts any label of at most 128 characters without control
# characters; this keeps it plain ASCII so it reads the same in the app, the
# iOS picker and a shell). A label that would exceed 128 characters keeps a
# 119-character prefix plus `-` and the first 8 hex of
# sha256("{client}/{slug}"). Display only: every later call uses ids. Pure.
rex_session_label() {
    local label hash
    label="$(printf '%s/%s' "$1" "$2" | LC_ALL=C tr -c 'A-Za-z0-9._/-' '-')"
    if (( ${#label} > 128 )); then
        hash="$(printf '%s/%s' "$1" "$2" | shasum -a 256 | cut -c1-8)"
        label="${label:0:119}-${hash}"
    fi
    echo "$label"
}

# rex_map_state PRESENT EXITED ROOT OTHERS — the Rex state mapping (table and
# evidence: drivers/rex.sh). Pure: no rex call, no environment;
# bin/fleet-selftest.sh feeds it every row.
#   PRESENT  true when the session and the handle's block still exist and the
#            block's program is still the process spawn started (pid match)
#   EXITED   true when Rex reports the block's program has exited (last_exit)
#   ROOT     state of the ROOT OSC 7501 record ('' = no root record): idle |
#            working | done | blocked | error | anything else
#   OTHERS   space-separated states of the child records (ids like build/test)
# Prints one contract word.
rex_map_state() {
    local present="${1:-}" exited="${2:-}" root="${3:-}" others="${4:-}" s
    if [[ "$present" != "true" || "$exited" == "true" ]]; then
        echo dead; return 0
    fi
    for s in $root $others; do
        [[ "$s" == "blocked" ]] && { echo blocked; return 0; }
    done
    case "$root" in
        error) echo blocked ;;   # the program says it failed and stopped: it waits on someone
        done)  echo done ;;
        *)     echo working ;;   # idle, working, no record, unknown
    esac
}

# REX_API_METHODS — the server API methods drivers/rex.sh depends on, directly
# (`rex api call`, `rex block call`) or through the CLI commands it runs
# (new -> session.create, kill -> session.destroy, capture -> terminal.format,
# send-key -> block.event / client.key).
REX_API_METHODS="server.version session.create session.destroy block.event client.key
com.superlogical.terminal.process com.superlogical.terminal.program_status
com.superlogical.terminal.format com.superlogical.terminal.write com.superlogical.terminal.modes"

# rex_api_fingerprint — read `rex api list --json` on stdin and print the
# sha256 of the input/args/output schemas of REX_API_METHODS, with every
# `description` removed (wording changes are not drift; a field, type or
# method appearing or disappearing is). A missing method contributes
# `MISSING <name>`. Prints nothing (exit 1) on unreadable input.
rex_api_fingerprint() {
    python3 -c '
import hashlib, json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
want = sys.argv[1].split()
found = {}
def take(m):
    name = (m.get("invoke") or {}).get("method") or m.get("name")
    if name in want:
        found[name] = {k: m.get(k) for k in ("input_schema", "args_schema", "output_schema")}
for m in d.get("methods") or []:
    take(m)
for bt in d.get("block_types") or []:
    for m in bt.get("methods") or []:
        take(m)
def strip(v):
    if isinstance(v, dict):
        return {k: strip(x) for k, x in v.items() if k != "description"}
    if isinstance(v, list):
        return [strip(x) for x in v]
    return v
h = hashlib.sha256()
for name in sorted(want):
    if name in found:
        h.update((name + " " + json.dumps(strip(found[name]), sort_keys=True) + "\n").encode())
    else:
        h.update(("MISSING " + name + "\n").encode())
print(h.hexdigest())
' "$REX_API_METHODS"
}

# rex_vcmp A B — print -1, 0 or 1 comparing two Rex versions such as
# 0.1.0-preview.18: numeric dotted core, then a pre-release sorts before its
# release, and pre-release fields compare numerically when both are numbers
# (preview.9 < preview.18), as text otherwise. Prints nothing (exit 1) when
# either value is empty.
rex_vcmp() {
    [[ -n "${1:-}" && -n "${2:-}" ]] || return 1
    python3 -c '
import sys
def key(v):
    core, _, pre = v.partition("-")
    nums = [int(x) if x.isdigit() else 0 for x in core.split(".")]
    nums += [0] * (4 - len(nums))
    fields = [(0, int(p), "") if p.isdigit() else (1, 0, p) for p in pre.split(".")] if pre else []
    return nums, (0 if pre else 1), fields
a, b = key(sys.argv[1]), key(sys.argv[2])
print((a > b) - (a < b))
' "$1" "$2"
}

# ── worker credential environment (LYS-786, layers 1 and 2) ──
# FLEET_PUSH_REFUSED_HELPER is the remote helper every worker push is rewritten
# to (url.<it>::.pushInsteadOf = "" matches every URL). No such helper exists,
# so git fails locally, before it opens any connection:
#   git: 'remote-fleet-worker-push-refused' is not a git command.
FLEET_PUSH_REFUSED_HELPER="fleet-worker-push-refused"

# fleet_worker_gh_dir DIR — make DIR (absolute; its parent must exist) an
# empty private (0700) directory for the worker's GH_CONFIG_DIR, so `gh` finds
# no stored login, and print it. An existing DIR is reused only when it is a
# real directory (no symlink), 0700 and empty. Returns 1, prints nothing,
# otherwise. Callers put DIR where their own cleanup removes it.
fleet_worker_gh_dir() {
    local d="${1:-}"
    [[ "$d" == /* && "$d" != */ ]] || return 1
    if [[ ! -e "$d" && ! -L "$d" ]]; then
        ( umask 077 && mkdir "$d" ) 2>/dev/null || return 1
    fi
    [[ -d "$d" && ! -L "$d" ]] || return 1
    [[ -z "$(ls -A "$d" 2>/dev/null)" && "$(stat -f %Lp "$d" 2>/dev/null)" == 700 ]] || return 1
    printf '%s\n' "$d"
}

# fleet_worker_cred_env GH_DIR — set two arrays for a worker's `env` launch line:
#   FLEET_WORKER_ENV_UNSET  -u options: no ssh-agent socket, no GitHub token,
#                           no askpass helper;
#   FLEET_WORKER_ENV_SET    assignments: git never prompts, no credential
#                           helper (an empty value resets the list, so the
#                           system osxkeychain helper is gone), every push is
#                           rewritten to FLEET_PUSH_REFUSED_HELPER, and `gh`
#                           reads the empty GH_DIR.
# The git settings travel as GIT_CONFIG_COUNT/KEY/VALUE (command scope), so
# they hold whatever the worker does to files in its worktree, its .git file
# included. They stop a worker that pushes because its model decided to; a
# worker that unsets them or goes looking for credentials is not stopped
# (.agent/SUMMARY.md of LYS-786, "Residual risk").
fleet_worker_cred_env() {
    # shellcheck disable=SC2034  # both arrays are read by the sourcing driver / t3-bump.sh
    FLEET_WORKER_ENV_UNSET=(-u SSH_AUTH_SOCK -u GH_TOKEN -u GITHUB_TOKEN -u GH_ENTERPRISE_TOKEN
                            -u GITHUB_ENTERPRISE_TOKEN -u GIT_ASKPASS -u SSH_ASKPASS)
    # shellcheck disable=SC2034  # read by the sourcing driver / t3-bump.sh
    FLEET_WORKER_ENV_SET=(GIT_TERMINAL_PROMPT=0 GIT_CONFIG_COUNT=2
                          GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=
                          "GIT_CONFIG_KEY_1=url.${FLEET_PUSH_REFUSED_HELPER}::.pushInsteadOf" GIT_CONFIG_VALUE_1=
                          "GH_CONFIG_DIR=$1")
}
