#!/usr/bin/env bash
# Tracing off FIRST, before any line can expand the key: an inherited
# SHELLOPTS=xtrace or `bash -x pi-orchestrator.sh` would otherwise print it
# (PS4 / BASH_XTRACEFD only matter while tracing is on, and it never is).
set +x
#
# pi-orchestrator.sh — start Pi as the fleet orchestrator (LYS-750 phase A).
#
# Pi is a SECOND, alternative orchestrator next to the Claude Code session in
# orchestrator/. Same context (orchestrator/AGENTS.md), same skills
# (skills/spec-writer, skills/dispatch, loaded by path from this checkout),
# same scripts. Pi orchestrates only: workers stay claude / codex, launched by
# bin/launch-worker.sh (from a Rex terminal that picks the rex backend).
# Design, install, live checks and rollback: patches/pi-rex-migration.md.
#
# Isolation: Pi runs with its own agent dir (settings, auth, MCP OAuth,
# sessions), materialized from the committed profile in pi/orchestrator/ at
#   ${FLEET_PI_HOME:-~/.local/state/fleet-pi-orchestrator}
# The global Pi profile (~/.pi/agent) is never read for config and never
# written by this script. Every launch rewrites settings.json and mcp.json
# there from the committed source (so a `git pull` takes effect on the next
# launch) and leaves everything else (auth.json, mcp-auth.json, sessions/)
# alone. Rollback = stop using this script and delete that directory.
#
# Credentials (LYS-787): keychain only, one table (CREDENTIALS below), one
# rule. Each enabled row's value is read from its named macOS keychain item and
# handed to Pi in its environment only: exported in this shell before
# `exec pi`, never an argument of any process (`ps`-safe), never printed. A
# value for that variable already in the environment is NEVER used: it is
# dropped, with one line naming the variable (value not shown). So the old
# `env -u OPENROUTER_API_KEY bin/pi-orchestrator.sh` workaround is no longer
# needed. A missing or empty item refuses the launch before anything is
# created; an inherited value is never a fallback. A disabled row is skipped
# silently (no keychain read, no refusal). Every other credential-like
# variable (the bin/pi-worker.sh list + LINEAR_API_KEY, LINEAR_ACCESS_TOKEN,
# SSH_AUTH_SOCK) is removed from Pi's environment, names printed: no human
# credential reaches the orchestrator. Adding a credential = adding a row.
#
# Usage:
#   pi-orchestrator.sh [--plan] [-- <extra pi args, e.g. --continue>]
#
#   --plan   print everything resolved (agent dir, model, packages in and out,
#            skills, MCP servers, context files, each credential row's
#            keychain item and state, the inherited variables that would be
#            ignored or removed — never a value) and exit 0 without starting
#            Pi, creating anything, reading the keychain or touching the
#            network.
#
# Environment:
#   FLEET_PI_HOME        agent dir (default ~/.local/state/fleet-pi-orchestrator);
#                        absolute; refused inside ~/.pi or inside this kit
#   FLEET_PI_EXTENSIONS  dir holding reviewStages/ and lysten-guardrails/
#                        (default ~/code/pi-extensions); referenced, never copied
#   (OPENROUTER_API_KEY and every other credential variable is NOT read from
#    the environment: see Credentials above)
#
# Refuses (exit 2, one line, nothing created; --plan too): a HOME that is not
# a clean absolute path; an agent dir that is or is inside ~/.pi (so
# ~/.pi/agent) or this kit — by case-insensitive spelling AND by filesystem
# identity (-ef on every existing ancestor: APFS case variants, symlinks); a
# caller PI_CODING_AGENT_DIR that names any other directory (a different
# spelling of the same directory is fine); a symlink at any depth inside an
# existing agent dir; a symlink that does not resolve to an existing directory
# anywhere on the paths of ~/.pi, the kit, the agent dir or the caller's
# PI_CODING_AGENT_DIR; among the extra args --agent-dir, --session-dir,
# --export, --api-key, and --session / --fork with anything but a bare
# session ID.
# Missing keychain item, pi or extension package: exit 1, one line, before Pi
# starts. Scrubbed from Pi's environment: the credential variables above,
# PI_CMUX_* (pi-cmux worker identity), every
# CMUX_* (Rex terminals can carry stale ones; launch-worker.sh checks Rex
# first for the same reason), PI_CODING_AGENT_SESSION_DIR (sessions stay in
# the agent dir). REX_BLOCK / REX_SESSION / REX_SERVER pass through untouched
# so launch-worker.sh run from Pi selects the rex backend. Outside a Rex
# terminal it warns and starts anyway. xtrace is forced off on the first line,
# so a traced shell never prints the key.
# These refusals guard against ACCIDENTAL misconfiguration; they are not a
# sandbox (threat model: patches/pi-rex-migration.md §8).

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
PROFILE="$KIT_ROOT/pi/orchestrator"
ORCH_DIR="$KIT_ROOT/orchestrator"

PI_PROVIDER=openrouter
PI_MODEL=google/gemini-4-carbon
# The credential table (LYS-787). One row per credential:
#   name|environment variable Pi reads|macOS keychain item|state
# state is `enabled` or `disabled: <reason>`. An enabled row's variable is set
# for Pi from its keychain item and from nowhere else; a disabled row is not
# read, not set, and its variable is removed like any stray credential.
# Adding a credential later is a row here, not new logic.
CREDENTIALS=(
    "openrouter|OPENROUTER_API_KEY|fleet-openrouter-key|enabled"
    "linear-engineering|LINEAR_API_KEY|fleet-linear-engineering|disabled: the identity does not exist yet (LYS-796)"
)
SKILLS=("$KIT_ROOT/skills/spec-writer" "$KIT_ROOT/skills/dispatch")
APPEND_FILE="$PROFILE/APPEND_SYSTEM.md"
PACKAGES_IN=(reviewStages lysten-guardrails)
# name|reason — printed by --plan; the profile's settings.json must not name them.
PACKAGES_OUT=(
    "pi-hindsight-memory|excluded: Hindsight is not part of this profile"
    "pi-cmux|excluded: the orchestrator runs in Rex, not cmux; its worker identity must not leak"
    "pi-subagents|excluded: workers start only through bin/launch-worker.sh"
    "pi-mcp-adapter|excluded: built-in MCP is used (agent-dir mcp.json + mcp-auth.json, nothing to install)"
)

die()  { echo "pi-orchestrator: $*" >&2; exit 1; }
refuse() { echo "pi-orchestrator: REFUSED: $*" >&2; exit 2; }
usage() { sed -n '/^# Usage:/,/^#   FLEET_PI_EXTENSIONS/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; }

# shown ARG — how an argument may appear in a message: a flag by its name
# only (never a `=value`, which may be a credential such as --api-key=…), any
# other word as itself. Messages never print a value that FOLLOWS a flag.
shown() { case "$1" in -*) printf '%s' "${1%%=*}" ;; *) printf '%s' "$1" ;; esac; }

PLAN=0
EXTRA=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --plan) PLAN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        --) shift; EXTRA=("$@"); break ;;
        -*) usage; echo "pi-orchestrator: unknown argument '$(shown "$1")' (value not shown; extra pi args go after --)" >&2; exit 2 ;;
        *) usage; echo "pi-orchestrator: unexpected positional argument (not shown; extra pi args go after --)" >&2; exit 2 ;;
    esac
done
# Extra pi args must not move config or session storage out of the agent dir,
# nor put a key in argv (pi 1.7.0 --help; none of these has a short form).
#   --agent-dir / --session-dir / --export / --api-key  always refused
#   --session / --fork  allowed only with a bare session ID ([A-Za-z0-9][A-Za-z0-9._-]*,
#                       not *.jsonl) — a path would read or append outside the agent dir
# --continue, --resume, --session-id <id>, --no-session … pass through.
session_id_ok() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && "$1" != *.jsonl ]]; }
i=0
while [[ $i -lt ${#EXTRA[@]} ]]; do
    a="${EXTRA[$i]}"
    case "$a" in
        --agent-dir|--agent-dir=*|--session-dir|--session-dir=*|--export|--export=*)
            refuse "'$a' among the extra pi args: the agent dir and its sessions are set by this script" ;;
        --api-key|--api-key=*)
            refuse "'--api-key' among the extra pi args: a key on the command line is visible to ps; the key comes from the keychain item only" ;;
        --session|--fork)
            v="${EXTRA[$((i + 1))]:-}"
            session_id_ok "$v" || refuse "'$a $(shown "${v:-<missing>}")' among the extra pi args: only a bare session ID is allowed (a path would put sessions outside the agent dir)"
            i=$((i + 1)) ;;
        --session=*|--fork=*)
            session_id_ok "${a#*=}" || refuse "'$a' among the extra pi args: only a bare session ID is allowed (a path would put sessions outside the agent dir)" ;;
    esac
    i=$((i + 1))
done

# abs_clean PATH — PATH without trailing slashes; fails unless absolute with
# no . or .. components (so the containment checks below cannot be fooled).
abs_clean() {
    local p="$1"
    while [[ "$p" == */ && "$p" != / ]]; do p="${p%/}"; done
    [[ "$p" == /* ]] || return 1
    [[ "/$p/" == */./* || "/$p/" == */../* ]] && return 1
    printf '%s\n' "$p"
}
# canon PATH — physical path of the deepest existing ancestor + the rest.
# Creates nothing.
canon() {
    local p="$1" rest=""
    while [[ ! -d "$p" ]]; do
        rest="/${p##*/}$rest"
        p="${p%/*}"
        [[ -z "$p" ]] && p=/
    done
    p="$(cd -P "$p" && pwd -P)" || return 1
    [[ "$p" == / ]] && p=""
    printf '%s%s\n' "$p" "$rest"
}
lower() { printf '%s\n' "$1" | tr '[:upper:]' '[:lower:]'; }
# inside A B — A is B or below it. Two tests, either is enough:
#  - by spelling, case-insensitively (APFS is case-insensitive by default, so
#    ~/.PI is ~/.pi; this also covers a B that does not exist yet);
#  - by filesystem identity: A or one of its existing ancestors IS B (-ef:
#    same device and inode, whatever the spelling, through symlinks).
inside() {
    local a="$1" b="$2" la lb
    la="$(lower "$a")"; lb="$(lower "$b")"
    [[ "$la" == "$lb" || "$la" == "$lb"/* ]] && return 0
    [[ -e "$b" ]] || return 1
    while :; do
        [[ -e "$a" && "$a" -ef "$b" ]] && return 0
        [[ "$a" == / || -z "$a" ]] && return 1
        a="${a%/*}"; [[ -z "$a" ]] && a=/
    done
}
# same_dir A B — the same directory: identical spelling, or both exist and are
# the same file, or neither tail exists yet and their existing ancestors are
# the same file with identical tails (canon output, so ancestors are physical).
same_dir() {
    [[ "$1" == "$2" ]] && return 0
    [[ -e "$1" && -e "$2" ]] && { [[ "$1" -ef "$2" ]]; return; }
    local a="$1" b="$2" ta="" tb=""
    while [[ ! -e "$a" ]]; do ta="/${a##*/}$ta"; a="${a%/*}"; [[ -z "$a" ]] && a=/; done
    while [[ ! -e "$b" ]]; do tb="/${b##*/}$tb"; b="${b%/*}"; [[ -z "$b" ]] && b=/; done
    [[ "$ta" == "$tb" && "$a" -ef "$b" ]]
}

# no_dangling PATH LABEL — every component of PATH is a real directory, a
# symlink to an existing directory, or absent. A symlink that does not resolve
# to an existing directory is refused: canon would treat it as a missing
# component, the identity checks would not see through it, and `mkdir -p`
# would later create its target (e.g. a dangling ~/.pi -> /x with
# FLEET_PI_HOME=/x/agent writes through ~/.pi/agent).
no_dangling() {
    local p="" rest="${1#/}" c
    while [[ -n "$rest" ]]; do
        c="${rest%%/*}"
        if [[ "$rest" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
        p="$p/$c"
        if [[ -L "$p" && ! -d "$p" ]]; then
            refuse "$2: $p is a symlink to '$(readlink "$p")', which is not an existing directory"
        fi
    done
}

[[ -n "${HOME:-}" ]] || refuse "HOME is not set"
HOME_CLEAN="$(abs_clean "$HOME")" || refuse "HOME must be an absolute path without . or .. components, got '$HOME'"
RAW_HOME="${FLEET_PI_HOME:-$HOME_CLEAN/.local/state/fleet-pi-orchestrator}"
CLEAN="$(abs_clean "$RAW_HOME")" || refuse "FLEET_PI_HOME must be an absolute path without . or .. components, got '$RAW_HOME'"
no_dangling "$HOME_CLEAN/.pi" "the global Pi dir (protected)"
no_dangling "$KIT_ROOT" "the kit checkout (protected)"
no_dangling "$CLEAN" "agent dir path"
AGENT_DIR="$(canon "$CLEAN")" || refuse "cannot resolve the agent dir '$CLEAN'"
DOT_PI="$(canon "$HOME_CLEAN/.pi")" || refuse "cannot resolve $HOME_CLEAN/.pi"
inside "$AGENT_DIR" "$DOT_PI" && refuse "agent dir $AGENT_DIR is inside $DOT_PI — the global Pi profile is never used by the orchestrator (set FLEET_PI_HOME elsewhere)"
inside "$AGENT_DIR" "$KIT_ROOT" && refuse "agent dir $AGENT_DIR is inside the kit checkout $KIT_ROOT — auth and sessions must live outside the repo"
if [[ -n "${PI_CODING_AGENT_DIR:-}" ]]; then
    CALLER="$(abs_clean "$PI_CODING_AGENT_DIR")" || refuse "PI_CODING_AGENT_DIR='$PI_CODING_AGENT_DIR' in your environment is not a clean absolute path; unset it"
    no_dangling "$CALLER" "PI_CODING_AGENT_DIR path"
    CALLER="$(canon "$CALLER")" || refuse "cannot resolve PI_CODING_AGENT_DIR '$CALLER'"
    same_dir "$CALLER" "$AGENT_DIR" || refuse "PI_CODING_AGENT_DIR in your environment points Pi at $CALLER, not the orchestrator profile $AGENT_DIR; unset it"
fi
# No symlink at ANY depth inside an existing agent dir: Pi and this script
# would write through it (sessions -> ~/.pi/agent/sessions, or one session
# file sessions/<cwd>/s.jsonl -> …, appended to on --continue). The dir holds
# only settings, auth, MCP state and sessions — nothing installs packages into
# it (patches/pi-rex-migration.md §3).
if [[ -d "$AGENT_DIR" ]]; then
    LINK="$(find "$AGENT_DIR" -mindepth 1 -type l -print 2>/dev/null || true)"
    LINK="${LINK%%$'\n'*}"
    [[ -z "$LINK" ]] || refuse "symlink inside the agent dir: $LINK -> $(readlink "$LINK") — Pi would write through it; remove it"
fi

EXT_RAW="${FLEET_PI_EXTENSIONS:-$HOME_CLEAN/code/pi-extensions}"
EXT_DIR="$(abs_clean "$EXT_RAW")" || refuse "FLEET_PI_EXTENSIONS must be an absolute path without . or .. components, got '$EXT_RAW'"
case "$EXT_DIR" in
    *[\|\&\\\"]*) refuse "FLEET_PI_EXTENSIONS contains one of | & \\ \" — not supported in the rendered settings.json" ;;
esac

# Parse the credential table, fail closed: exactly four '|'-separated
# non-empty fields, a variable name, an item name, a known state.
CRED_NAMES=() CRED_VARS=() CRED_ITEMS=() CRED_ON=() CRED_STATES=()
for row in "${CREDENTIALS[@]}"; do
    rest="${row//[^|]/}"
    [[ ${#rest} -eq 3 ]] || die "internal: credential row '${row%%|*}' does not have four fields"
    c_name="${row%%|*}"; rest="${row#*|}"
    c_var="${rest%%|*}"; rest="${rest#*|}"
    c_item="${rest%%|*}"; c_state="${rest#*|}"
    [[ -n "$c_name" && -n "$c_item" && -n "$c_state" && "$c_var" =~ ^[A-Z_][A-Z0-9_]*$ && "$c_item" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
        || die "internal: credential row '$c_name' is malformed"
    case "$c_state" in
        enabled) CRED_ON+=(1) ;;
        "disabled: "?*) CRED_ON+=(0) ;;
        *) die "internal: credential row '$c_name' has state '$c_state' (want enabled or disabled: <reason>)" ;;
    esac
    CRED_NAMES+=("$c_name") CRED_VARS+=("$c_var") CRED_ITEMS+=("$c_item") CRED_STATES+=("$c_state")
done
# enabled_var NAME — NAME is the variable of an enabled row.
enabled_var() {
    local j
    for j in "${!CRED_VARS[@]}"; do
        [[ "${CRED_ON[$j]}" == 1 && "${CRED_VARS[$j]}" == "$1" ]] && return 0
    done
    return 1
}

# Variables Pi must not inherit. Values are never read here, only names.
#   IGNORED  an enabled row's variable set in the environment: dropped; Pi
#            gets the keychain value instead
#   REMOVED  every other credential-like variable: the bin/pi-worker.sh list
#            (provider keys, cloud credentials, GH_TOKEN, GITHUB_TOKEN …)
#            + LINEAR_API_KEY, LINEAR_ACCESS_TOKEN, SSH_AUTH_SOCK
#   SCRUB    harness identity variables (silent, as before)
SCRUB=() IGNORED=() REMOVED=()
while IFS= read -r v; do
    if enabled_var "$v"; then IGNORED+=("$v"); continue; fi
    case "$v" in
        PI_CMUX_*|CMUX_*|PI_CODING_AGENT_SESSION_DIR) SCRUB+=("$v") ;;
        *_API_KEY|*_API_TOKEN|*_AUTH_TOKEN|*_OAUTH_TOKEN|*_SESSION_TOKEN|*_ACCESS_KEY_ID|*_SECRET_ACCESS_KEY) REMOVED+=("$v") ;;
        AWS_*|ANTHROPIC_*|OPENAI_*|OPENROUTER_*|AZURE_OPENAI_*|CLOUDFLARE_*|GOOGLE_CLOUD_*|GOOGLE_APPLICATION_CREDENTIALS) REMOVED+=("$v") ;;
        AI_GATEWAY_*|HF_TOKEN|GH_TOKEN|GITHUB_TOKEN|COPILOT_GITHUB_TOKEN) REMOVED+=("$v") ;;
        LINEAR_API_KEY|LINEAR_ACCESS_TOKEN|SSH_AUTH_SOCK) REMOVED+=("$v") ;;
    esac
done < <(compgen -e)
# A disabled row's variable is always a stray credential, whatever its name.
for j in "${!CRED_VARS[@]}"; do
    [[ "${CRED_ON[$j]}" == 1 ]] && continue
    v="${CRED_VARS[$j]}"
    [[ -n "${!v+x}" ]] || continue
    case " ${REMOVED[*]+"${REMOVED[*]}"} " in *" $v "*) ;; *) REMOVED+=("$v") ;; esac
done

IN_REX=""
[[ -n "${REX_SESSION:-}" ]] && IN_REX="REX_SESSION"
[[ -z "$IN_REX" && -n "${REX_BLOCK:-}" ]] && IN_REX="REX_BLOCK"

PI_ARGV=(--agent-dir "$AGENT_DIR" --provider "$PI_PROVIDER" --model "$PI_MODEL" --no-skills)
for s in "${SKILLS[@]}"; do PI_ARGV+=(--skill "$s"); done
PI_ARGV+=(--append-system-prompt "$APPEND_FILE")
PI_ARGV+=("${EXTRA[@]+"${EXTRA[@]}"}")

# context_files — what Pi's discovery loads with cwd orchestrator/: the agent
# dir's file, then for every directory from / down to cwd the FIRST of
# AGENTS.override.md AGENTS.md AGENTS.MD CLAUDE.md CLAUDE.MD (pi 1.7.0
# resource-loader). One file per directory: orchestrator/CLAUDE.md is never
# read because AGENTS.md wins.
first_context() {
    local f
    for f in AGENTS.override.md AGENTS.md AGENTS.MD CLAUDE.md CLAUDE.MD; do
        [[ -f "$1/$f" ]] && { printf '%s\n' "$1/$f"; return 0; }
    done
    return 1
}
context_files() {
    local d="$ORCH_DIR" f found=()
    while :; do
        if f="$(first_context "${d:-/}")"; then found=("$f" "${found[@]+"${found[@]}"}"); fi
        [[ -z "$d" ]] && break
        d="${d%/*}"
    done
    if [[ -d "$AGENT_DIR" ]]; then first_context "$AGENT_DIR" || true; fi
    printf '%s\n' "${found[@]+"${found[@]}"}"
}

if [[ $PLAN -eq 1 ]]; then
    echo "pi-orchestrator plan (nothing started, nothing created, keychain not read)"
    echo "kit: $KIT_ROOT"
    echo "cwd: $ORCH_DIR"
    if [[ -d "$AGENT_DIR" ]]; then st="exists"; else st="created on first launch"; fi
    echo "agent-dir: $AGENT_DIR ($st; settings.json + mcp.json rewritten from $PROFILE each launch, auth/sessions kept)"
    echo "pi: $(command -v pi || echo 'NOT FOUND on PATH')"
    echo "model: $PI_PROVIDER/$PI_MODEL"
    for p in "${PACKAGES_IN[@]}"; do
        if [[ -d "$EXT_DIR/$p" ]]; then st=ok; else st=MISSING; fi
        echo "package-in: $EXT_DIR/$p ($st)"
    done
    for p in "${PACKAGES_OUT[@]}"; do echo "package-out: ${p%%|*} — ${p#*|}"; done
    if command -v python3 >/dev/null 2>&1; then
        python3 -c '
import json, sys
for name, cfg in json.load(open(sys.argv[1]))["mcpServers"].items():
    print("mcp-server: %s %s (built-in MCP, exposure %s, OAuth state in the agent dir)" % (name, cfg.get("url", cfg.get("command", "?")), cfg.get("exposure", "codemode")))
' "$PROFILE/mcp.json"
    else
        echo "mcp-server: see $PROFILE/mcp.json"
    fi
    for s in "${SKILLS[@]}"; do echo "skill: $s"; done
    echo "skills-discovery: off (--no-skills): only the skills above load"
    while IFS= read -r f; do [[ -n "$f" ]] && echo "context-file: $f"; done < <(context_files)
    echo "append-system-prompt: $APPEND_FILE"
    for j in "${!CRED_VARS[@]}"; do
        if [[ "${CRED_ON[$j]}" == 1 ]]; then
            echo "key: macOS keychain item ${CRED_ITEMS[$j]} -> ${CRED_VARS[$j]} (${CRED_NAMES[$j]}; enabled, read at launch; the environment is never used)"
        else
            echo "key: macOS keychain item ${CRED_ITEMS[$j]} -> ${CRED_VARS[$j]} (${CRED_NAMES[$j]}; ${CRED_STATES[$j]}; not read, not set)"
        fi
    done
    echo "env-ignored: ${IGNORED[*]:-none} (inherited values never used; the keychain item is)"
    echo "env-removed: ${REMOVED[*]:-none} (credential-like, not an enabled row)"
    if [[ -n "$IN_REX" ]]; then
        echo "rex: in a Rex terminal ($IN_REX) — launch-worker.sh will select the rex backend"
    else
        echo "rex: WARNING not in a Rex terminal (REX_BLOCK / REX_SESSION unset)"
    fi
    echo "env-scrub: PI_CMUX_* CMUX_* PI_CODING_AGENT_SESSION_DIR${SCRUB[0]:+ (set now: ${SCRUB[*]})}"
    echo "env-pass: REX_BLOCK REX_SESSION REX_SERVER (untouched)"
    printf 'pi-argv: pi'; printf ' %q' "${PI_ARGV[@]}"; echo
    exit 0
fi

# ── real launch: every check before anything is created ──
if [[ -z "$IN_REX" ]]; then
    echo "pi-orchestrator: warning: not in a Rex terminal (REX_BLOCK / REX_SESSION unset). Rex is this orchestrator's control plane: launch-worker.sh will not pick the rex backend from here. Starting anyway." >&2
fi
PI_BIN="$(command -v pi)" || die "pi not found on PATH (npm i -g @earendil-works/pi-coding-agent). Nothing was created."
for p in "${PACKAGES_IN[@]}"; do
    [[ -d "$EXT_DIR/$p" ]] || die "extension package $EXT_DIR/$p not found (set FLEET_PI_EXTENSIONS). Pi was not started; nothing was created."
done
for s in "${SKILLS[@]}"; do [[ -f "$s/SKILL.md" ]] || die "skill $s/SKILL.md not found. Nothing was created."; done

# Every enabled row's value, from its keychain item only. Command
# substitution: the value travels through a pipe into this shell, never
# through an argument list. A disabled row is never read.
KEYS=()
for j in "${!CRED_VARS[@]}"; do
    KEYS+=("")
    [[ "${CRED_ON[$j]}" == 1 ]] || continue
    KEY=""
    if command -v security >/dev/null 2>&1; then
        KEY="$(security find-generic-password -s "${CRED_ITEMS[$j]}" -w 2>/dev/null)" || KEY=""
    fi
    if [[ -z "$KEY" ]]; then
        KEYS=()
        die "no ${CRED_NAMES[$j]} key: keychain item ${CRED_ITEMS[$j]} is missing or empty (an inherited ${CRED_VARS[$j]} is never used). Store it once with: security add-generic-password -U -a \"\$USER\" -s ${CRED_ITEMS[$j]} -w   (paste the key at the prompt). Pi was not started; nothing was created."
    fi
    KEYS[$j]="$KEY"
    KEY=""
done

# ── materialize the profile (idempotent; auth and sessions untouched) ──
umask 077
mkdir -p "$AGENT_DIR"
TMP="$AGENT_DIR/.settings.json.tmp.$$"
sed "s|@FLEET_PI_EXTENSIONS@|$EXT_DIR|g" "$PROFILE/settings.json" > "$TMP"
mv -f "$TMP" "$AGENT_DIR/settings.json"
TMP="$AGENT_DIR/.mcp.json.tmp.$$"
cp "$PROFILE/mcp.json" "$TMP"
mv -f "$TMP" "$AGENT_DIR/mcp.json"

# The keys go into this shell's environment and Pi inherits them: never an
# argument of any process (no `env VAR=…`, no --api-key), so `ps` never shows
# them. Scrubbed variables are unset here for the same reason. Names only.
[[ ${#IGNORED[@]} -eq 0 ]] || echo "pi-orchestrator: ignored inherited ${IGNORED[*]} (value not used; taken from the keychain item instead)" >&2
[[ ${#REMOVED[@]} -eq 0 ]] || echo "pi-orchestrator: removed from Pi's environment: ${REMOVED[*]}" >&2
for v in "${SCRUB[@]+"${SCRUB[@]}"}" "${IGNORED[@]+"${IGNORED[@]}"}" "${REMOVED[@]+"${REMOVED[@]}"}"; do unset "$v"; done
for j in "${!CRED_VARS[@]}"; do
    [[ "${CRED_ON[$j]}" == 1 ]] || continue
    export "${CRED_VARS[$j]}=${KEYS[$j]}"
    KEYS[$j]=""
done
export PI_CODING_AGENT_DIR="$AGENT_DIR"
cd "$ORCH_DIR"
exec "$PI_BIN" "${PI_ARGV[@]}"
