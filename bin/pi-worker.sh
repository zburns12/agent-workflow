#!/usr/bin/env bash
# Tracing off FIRST, before any line can expand the key: an inherited
# SHELLOPTS=xtrace or `bash -x pi-worker.sh` would otherwise print it.
set +x
#
# pi-worker.sh — start Pi as a fleet WORKER inside its Rex session (LYS-771).
#
# Never run by hand for a real task: drivers/rex.sh (reached only through
# bin/launch-worker.sh) asks Rex to run this script as the session's program,
# in the worker's worktree. It turns the route the driver passes as plain
# arguments (no secret in any of them) into a Pi run, the way
# bin/pi-orchestrator.sh does for the orchestrator:
#
#   1. Agent dir, one per worker, materialised from the committed profile in
#      pi/worker/ at
#        ${FLEET_PI_WORKER_HOME:-~/.local/state/fleet-pi-worker}/<client>--<slug>
#      settings.json (reviewStages + lysten-guardrails referenced by path
#      through @FLEET_PI_EXTENSIONS@, never copied) and models.json for the
#      route (pi 1.7.0 reads custom providers and per-provider request options
#      from <agent-dir>/models.json: docs/configuration.md "Agent directory",
#      docs/models.md "Configure a compatible endpoint"):
#        openrouter  providers.openrouter.compat.openRouterRouting =
#                    { only: [<upstream>], allow_fallbacks: false } — pi-ai
#                    sends it as the request's `provider` field
#                    (pi-ai dist/api/openai-completions.js), merged onto every
#                    built-in OpenRouter chat model (dist/core/provider-composer.js
#                    applyModelsJson / mergeCompat)
#        lmstudio    a custom provider at http://127.0.0.1:1234/v1
#                    (openai-completions) with a literal dummy apiKey and the
#                    pinned model as its only model
#      Every launch rewrites settings.json and models.json; sessions stay.
#   2. Key (openrouter only): read in THIS process from the keychain item the
#      route names — only fleet-openrouter-internal or
#      fleet-openrouter-confidential — and exported to Pi's environment. Never
#      an argument of any process, never written to a file, never printed.
#      An inherited OPENROUTER_API_KEY is never used (the item decides which
#      key, hence which data class, the worker runs under). lmstudio never
#      reads the keychain.
#   3. LM Studio (lmstudio only): the server must answer on 127.0.0.1:1234 and
#      list the pinned model. This script never starts the server or loads a
#      model.
#   4. Environment scrub, then `exec pi` (Pi keeps the pid Rex reports).
#
# Usage:
#   pi-worker.sh --client C --slug S --worktree DIR --provider openrouter|lmstudio
#                --model M --upstream U|- --key ITEM|- [--plan] -- <opening prompt>
#
#   --plan   print what would happen and exit 0: reads no keychain, contacts
#            no server, creates nothing, never runs pi.
#
# Environment:
#   FLEET_PI_WORKER_HOME  parent of the per-worker agent dirs (absolute; default
#                         ~/.local/state/fleet-pi-worker)
#   FLEET_PI_EXTENSIONS   dir holding reviewStages/ and lysten-guardrails/
#                         (default ~/code/pi-extensions)
#
# Exit codes: 0 Pi started (exec) / --plan printed; 1 a missing prerequisite
# (pi, extension package, keychain item, LM Studio server or model), one line,
# before Pi starts; 2 usage or a refused path, one line, nothing created.
#
# Refused paths: a HOME that is not a clean absolute path; an agent dir at or
# inside ~/.pi, this kit, the orchestrator's agent dir
# (${FLEET_PI_HOME:-~/.local/state/fleet-pi-orchestrator}) or the worktree —
# or containing one of them — by case-insensitive spelling and by filesystem
# identity (-ef on every existing ancestor); a symlink at any depth inside an
# existing agent dir; a symlink that does not resolve to an existing directory
# on any of those paths.
#
# Scrubbed from Pi's environment: every PI_* (then this script sets
# PI_CODING_AGENT_DIR, PI_PROGRAM_STATUS=1 and PI_OFFLINE=1), every CMUX_*,
# CLAUDECODE / CLAUDE_CODE_* / T3CODE_*, FLEET_DRIVER_CALLER, FLEET_BACKEND,
# FLEET_REX_TTY, FLEET_ROUTE_*, FLEET_DATA_CLASS, and every provider
# credential variable (*_API_KEY, *_API_TOKEN, *_AUTH_TOKEN, *_OAUTH_TOKEN,
# *_SESSION_TOKEN, *_ACCESS_KEY_ID, *_SECRET_ACCESS_KEY, AWS_*, ANTHROPIC_*,
# OPENAI_*, OPENROUTER_*, AZURE_OPENAI_*, CLOUDFLARE_*, GOOGLE_CLOUD_*,
# GOOGLE_APPLICATION_CREDENTIALS, AI_GATEWAY_*, HF_TOKEN, GH_TOKEN,
# GITHUB_TOKEN, COPILOT_GITHUB_TOKEN). Only the openrouter route then exports
# OPENROUTER_API_KEY.
# These guard against ACCIDENTAL misconfiguration; they are not a sandbox
# (patches/pi-rex-migration.md §8 applies to workers too).

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
PROFILE="$KIT_ROOT/pi/worker"
APPEND_FILE="$PROFILE/APPEND_SYSTEM.md"
PACKAGES_IN=(reviewStages lysten-guardrails)
KEY_ITEMS="fleet-openrouter-internal fleet-openrouter-confidential"   # shared block S3
LMSTUDIO_URL="http://127.0.0.1:1234/v1"                              # shared block S3

die()    { echo "pi-worker: $*" >&2; exit 1; }
refuse() { echo "pi-worker: REFUSED: $*" >&2; exit 2; }
usage_fail() { echo "pi-worker: $* (usage: pi-worker.sh --client C --slug S --worktree DIR --provider P --model M --upstream U --key ITEM [--plan] -- <prompt>)" >&2; exit 2; }

PLAN=0 CLIENT="" SLUG="" WT_RAW="" PROVIDER="" MODEL="" UPSTREAM="" KEY_ITEM="" PROMPT="" HAVE_PROMPT=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --plan) PLAN=1; shift; continue ;;
        --) shift; [[ $# -eq 1 ]] || usage_fail "exactly one opening prompt must follow --"; PROMPT="$1"; HAVE_PROMPT=1; shift; break ;;
        --client|--slug|--worktree|--provider|--model|--upstream|--key)
            [[ $# -ge 2 ]] || usage_fail "$1 needs a value" ;;
        *) usage_fail "unknown argument '${1%%=*}'" ;;
    esac
    case "$1" in
        --client) CLIENT="$2" ;;
        --slug) SLUG="$2" ;;
        --worktree) WT_RAW="$2" ;;
        --provider) PROVIDER="$2" ;;
        --model) MODEL="$2" ;;
        --upstream) UPSTREAM="$2" ;;
        --key) KEY_ITEM="$2" ;;
    esac
    shift 2
done
[[ $HAVE_PROMPT -eq 1 && -n "$PROMPT" ]] || usage_fail "missing the opening prompt after --"
NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'
[[ "$CLIENT" =~ $NAME_RE && "$SLUG" =~ $NAME_RE ]] || usage_fail "--client and --slug must match [A-Za-z0-9][A-Za-z0-9._-]*"
[[ "$MODEL" =~ ^[A-Za-z0-9._:/-]+$ ]] || usage_fail "--model has unexpected characters"
case "$PROVIDER" in
    openrouter)
        [[ "$UPSTREAM" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || usage_fail "provider openrouter needs --upstream <OpenRouter provider slug>"
        KEY_OK=0
        for k in $KEY_ITEMS; do [[ "$KEY_ITEM" == "$k" ]] && KEY_OK=1; done
        [[ $KEY_OK -eq 1 ]] || refuse "keychain item '$KEY_ITEM' is not a fleet key item (only: $KEY_ITEMS)"
        ;;
    lmstudio)
        [[ "$UPSTREAM" == "-" && "$KEY_ITEM" == "-" ]] || usage_fail "provider lmstudio takes --upstream - --key -"
        ;;
    *) usage_fail "--provider must be openrouter or lmstudio" ;;
esac

# ── path refusals (same rules as bin/pi-orchestrator.sh) ──
# abs_clean PATH — PATH without trailing slashes; fails unless absolute with
# no . or .. components.
abs_clean() {
    local p="$1"
    while [[ "$p" == */ && "$p" != / ]]; do p="${p%/}"; done
    [[ "$p" == /* ]] || return 1
    [[ "/$p/" == */./* || "/$p/" == */../* ]] && return 1
    printf '%s\n' "$p"
}
# canon PATH — physical path of the deepest existing ancestor + the rest.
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
# inside A B — A is B or below it: by case-insensitive spelling, or by
# filesystem identity of A or one of its existing ancestors with B.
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
# no_dangling PATH LABEL — refuse a component that is a symlink not resolving
# to an existing directory (mkdir -p would create its target).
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
WT_CLEAN="$(abs_clean "$WT_RAW")" || usage_fail "--worktree must be an absolute path without . or .. components"
no_dangling "$WT_CLEAN" "the worktree path"
[[ -d "$WT_CLEAN" ]] || die "worktree $WT_CLEAN does not exist"
WORKTREE="$(cd -P "$WT_CLEAN" && pwd -P)"
[[ -f "$WORKTREE/.agent/SPEC.md" ]] || die "no .agent/SPEC.md in the worktree $WORKTREE — not a fleet worktree"
HOME_RAW="${FLEET_PI_WORKER_HOME:-$HOME_CLEAN/.local/state/fleet-pi-worker}"
WHOME="$(abs_clean "$HOME_RAW")" || refuse "FLEET_PI_WORKER_HOME must be an absolute path without . or .. components, got '$HOME_RAW'"
CLEAN="$WHOME/${CLIENT}--${SLUG}"
no_dangling "$HOME_CLEAN/.pi" "the global Pi dir (protected)"
no_dangling "$KIT_ROOT" "the kit checkout (protected)"
no_dangling "$CLEAN" "agent dir path"
AGENT_DIR="$(canon "$CLEAN")" || refuse "cannot resolve the agent dir '$CLEAN'"
DOT_PI="$(canon "$HOME_CLEAN/.pi")" || refuse "cannot resolve $HOME_CLEAN/.pi"
# protected NAME PATH — the agent dir may be neither at/inside PATH nor contain it.
protected() {
    inside "$AGENT_DIR" "$2" && refuse "agent dir $AGENT_DIR is inside $1 $2 (set FLEET_PI_WORKER_HOME elsewhere)"
    inside "$2" "$AGENT_DIR" && refuse "agent dir $AGENT_DIR contains $1 $2 (set FLEET_PI_WORKER_HOME elsewhere)"
    return 0
}
protected "the global Pi dir" "$DOT_PI"
protected "the kit checkout" "$KIT_ROOT"
protected "the worktree" "$WORKTREE"
ORCH_DIRS=("$HOME_CLEAN/.local/state/fleet-pi-orchestrator")
if [[ -n "${FLEET_PI_HOME:-}" ]] && o="$(abs_clean "$FLEET_PI_HOME")"; then ORCH_DIRS+=("$o"); fi
for o in "${ORCH_DIRS[@]}"; do
    no_dangling "$o" "the orchestrator's agent dir (protected)"
    o="$(canon "$o")" || refuse "cannot resolve the orchestrator's agent dir"
    protected "the orchestrator's agent dir" "$o"
done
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

# The repo's own context file only: Pi's discovery (--no-context-files turns
# it off) would also load AGENTS.md / CLAUDE.md from every parent directory of
# the worktree and from the agent dir. The worktree root's first of Pi's names
# is appended instead; a symlinked one (content from outside the repo) is not.
CTX=""
for f in AGENTS.override.md AGENTS.md AGENTS.MD CLAUDE.md CLAUDE.MD; do
    if [[ -f "$WORKTREE/$f" && ! -L "$WORKTREE/$f" ]]; then CTX="$WORKTREE/$f"; break; fi
done

PI_ARGV=(--agent-dir "$AGENT_DIR" --provider "$PROVIDER" --model "$MODEL"
         --no-mcp --no-skills --no-prompt-templates --no-context-files --no-approve
         --name "$CLIENT/$SLUG" --append-system-prompt "$APPEND_FILE")
[[ -n "$CTX" ]] && PI_ARGV+=(--append-system-prompt "$CTX")
PI_ARGV+=(-- "$PROMPT")

if [[ $PLAN -eq 1 ]]; then
    echo "pi-worker plan (nothing started, nothing created, keychain not read, no server contacted)"
    echo "kit: $KIT_ROOT"
    echo "worktree: $WORKTREE"
    if [[ -d "$AGENT_DIR" ]]; then st="exists"; else st="created at launch"; fi
    echo "agent-dir: $AGENT_DIR ($st; settings.json + models.json rewritten from $PROFILE each launch, sessions kept)"
    echo "pi: $(command -v pi || echo 'NOT FOUND on PATH')"
    echo "model: $PROVIDER/$MODEL"
    if [[ "$PROVIDER" == openrouter ]]; then
        echo "openrouter-routing: only [$UPSTREAM], allow_fallbacks false (models.json providers.openrouter.compat.openRouterRouting)"
        echo "key: macOS keychain item $KEY_ITEM (read at launch, in this process, into Pi's environment only)"
    else
        echo "lmstudio: $LMSTUDIO_URL, model $MODEL must be listed by GET /models (checked at launch; never started here)"
        echo "key: none (no keychain read, no provider key variable)"
    fi
    for p in "${PACKAGES_IN[@]}"; do
        if [[ -d "$EXT_DIR/$p" ]]; then st=ok; else st=MISSING; fi
        echo "package-in: $EXT_DIR/$p ($st)"
    done
    echo "package-out: pi-hindsight-memory, pi-cmux, pi-subagents, any MCP server (--no-mcp)"
    echo "context-file: ${CTX:-none in the worktree root} (discovery off: --no-context-files)"
    echo "append-system-prompt: $APPEND_FILE"
    echo "env-scrub: PI_* CMUX_* CLAUDECODE CLAUDE_CODE_* T3CODE_* FLEET_DRIVER_CALLER FLEET_BACKEND FLEET_REX_TTY FLEET_ROUTE_* FLEET_DATA_CLASS + provider credential variables"
    KEY_SET=""
    [[ "$PROVIDER" == openrouter ]] && KEY_SET=" OPENROUTER_API_KEY=<from the keychain>"
    echo "env-set: PI_CODING_AGENT_DIR=$AGENT_DIR PI_PROGRAM_STATUS=1 PI_OFFLINE=1$KEY_SET"
    printf 'pi-argv: pi'; printf ' %q' "${PI_ARGV[@]}"; echo
    exit 0
fi

# ── real launch: every check before anything is created ──
PI_BIN="$(command -v pi)" || die "pi not found on PATH (npm i -g @earendil-works/pi-coding-agent). Nothing was created."
for p in "${PACKAGES_IN[@]}"; do
    [[ -d "$EXT_DIR/$p" ]] || die "extension package $EXT_DIR/$p not found (set FLEET_PI_EXTENSIONS). Pi was not started; nothing was created."
done
for f in settings.json "models.$PROVIDER.json" APPEND_SYSTEM.md; do
    [[ -f "$PROFILE/$f" ]] || die "profile file $PROFILE/$f is missing. Pi was not started; nothing was created."
done

KEY=""
if [[ "$PROVIDER" == lmstudio ]]; then
    # Probe only: no key, no start. curl's stdout goes straight to python.
    LISTED="$(curl -fsS --noproxy '*' --connect-timeout 2 --max-time 5 "$LMSTUDIO_URL/models" 2>/dev/null \
        | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("noanswer"); sys.exit(0)
ids = [m.get("id") for m in (d.get("data") or []) if isinstance(m, dict)]
print("listed" if sys.argv[1] in ids else "unlisted")
' "$MODEL")" || LISTED="noanswer"
    case "$LISTED" in
        listed) ;;
        unlisted) die "LM Studio at $LMSTUDIO_URL does not list model $MODEL — load it in LM Studio (or: lms load $MODEL), then relaunch. Pi was not started; nothing was created." ;;
        *) die "LM Studio is not answering at $LMSTUDIO_URL — start it with: lms server start (and load $MODEL), then relaunch. Pi was not started; nothing was created." ;;
    esac
else
    command -v security >/dev/null 2>&1 || die "macOS security tool not found; cannot read keychain item $KEY_ITEM. Pi was not started; nothing was created."
    # Command substitution: the key travels through a pipe into this shell,
    # never through an argument list.
    KEY="$(security find-generic-password -s "$KEY_ITEM" -w 2>/dev/null)" || KEY=""
    [[ -n "$KEY" ]] || die "keychain item $KEY_ITEM is missing or empty. Store it once with: security add-generic-password -U -a \"\$USER\" -s $KEY_ITEM -w   (paste the key at the prompt). Pi was not started; nothing was created."
fi

# ── materialise the profile (sessions untouched) ──
umask 077
mkdir -p "$AGENT_DIR"
TMP="$AGENT_DIR/.settings.json.tmp.$$"
sed "s|@FLEET_PI_EXTENSIONS@|$EXT_DIR|g" "$PROFILE/settings.json" > "$TMP"
mv -f "$TMP" "$AGENT_DIR/settings.json"
TMP="$AGENT_DIR/.models.json.tmp.$$"
sed -e "s|@FLEET_PI_UPSTREAM@|$UPSTREAM|g" -e "s|@FLEET_PI_MODEL@|$MODEL|g" "$PROFILE/models.$PROVIDER.json" > "$TMP"
mv -f "$TMP" "$AGENT_DIR/models.json"

# ── environment: scrub, then set; the key only via export (never argv) ──
while IFS= read -r v; do
    case "$v" in
        PI_*|CMUX_*|CLAUDECODE|CLAUDE_CODE_*|T3CODE_*|FLEET_DRIVER_CALLER|FLEET_BACKEND|FLEET_REX_TTY|FLEET_ROUTE_*|FLEET_DATA_CLASS) ;;
        *_API_KEY|*_API_TOKEN|*_AUTH_TOKEN|*_OAUTH_TOKEN|*_SESSION_TOKEN|*_ACCESS_KEY_ID|*_SECRET_ACCESS_KEY) ;;
        AWS_*|ANTHROPIC_*|OPENAI_*|OPENROUTER_*|AZURE_OPENAI_*|CLOUDFLARE_*|GOOGLE_CLOUD_*|GOOGLE_APPLICATION_CREDENTIALS) ;;
        AI_GATEWAY_*|HF_TOKEN|GH_TOKEN|GITHUB_TOKEN|COPILOT_GITHUB_TOKEN) ;;
        *) continue ;;
    esac
    unset "$v" 2>/dev/null || true
done < <(compgen -e)
export PI_CODING_AGENT_DIR="$AGENT_DIR"
export PI_PROGRAM_STATUS=1   # report OSC 7501 to Rex without waiting for the support query
export PI_OFFLINE=1          # no startup version check / catalog refresh from pi.dev
if [[ "$PROVIDER" == openrouter ]]; then
    export OPENROUTER_API_KEY="$KEY"
fi
KEY=""
cd "$WORKTREE"
exec "$PI_BIN" "${PI_ARGV[@]}"
