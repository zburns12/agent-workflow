#!/usr/bin/env bash
#
# t3-bump.sh — keep the T3 pin (t3/t3.env T3_VERSION) in step with the T3 Code
# servers the fleet dispatches to, the herdr pin (drivers/herdr.env) in
# step with the herdr installed on each host, and the Rex pin (drivers/rex.env)
# in step with the local Rex CLI and server. The T3 desktop app auto-updates
# and herdr has no pin of its own, so both drift; drivers/t3code.sh and
# drivers/herdr.sh only WARN on drift at spawn — this is the hard signal.
# Cadence: run `check` weekly (README, computers.md); it is not scheduled
# anywhere.
#
# Usage:
#   t3-bump.sh check
#       T3: prints the pin, the local server's running version, npm `latest`,
#       and each remote host's running version (hosts from computers.md `SSH:`
#       lines; a host whose ssh is not non-interactive-ready is skipped
#       quietly). T3 drift = pin != local server.
#       herdr: prints the pin (version, protocol, schema sha256), the local
#       binary's three values, https://herdr.dev/latest.json, and each remote
#       host's `herdr --version` (same hosts, same quiet-skip rule). herdr
#       drift = local binary != pin in any of the three, or a remote host that
#       answered with another version. A newer latest.json is a note, not
#       drift.
#       rex (LYS-725; skipped without a word when no rex CLI resolves — see
#       rex_resolve_bin in drivers/_contract.sh): prints the pin, the CLI's
#       version / API revision, and the local Rex server's version / API
#       revision / program_status / API fingerprint (server: FLEET_REX_SERVER,
#       a unix:// address, else the local server; never a remote host). rex
#       drift = CLI != pin, server build != CLI build (the app updated the CLI
#       but the server still runs the old build until restarted), server
#       without program_status, or server API fingerprint != pin.
#       The LAST line names the tool(s) that drifted. Exit 0 when all match;
#       1 on drift in any; 3 when nothing drifted but a local version
#       cannot be read (T3 server down, herdr not installed, Rex server not
#       running).
#   t3-bump.sh to <version>
#       Rewrites T3_VERSION in t3/t3.env, runs bin/t3-smoke.sh against a
#       scratch server of that version, and on green prints the remaining
#       manual steps. On red (or interrupt) it restores the old pin. It never
#       commits, pushes, mints a token, or restarts anything.
#   t3-bump.sh herdr-to <version>
#       herdr's counterpart. Install <version> locally first (it refuses
#       otherwise); rewrites HERDR_VERSION, HERDR_PROTOCOL and
#       HERDR_SCHEMA_SHA256 in drivers/herdr.env from the INSTALLED binary,
#       runs bin/fleet-selftest.sh, restores the old pin on red (or
#       interrupt), and prints the manual steps. Never installs, updates,
#       commits or restarts anything.
#   t3-bump.sh rex-to <version>
#       Rex's counterpart. The CLI AND the local Rex server must both already
#       run <version> (let the app update, restart the server); rewrites
#       REX_VERSION, REX_CLI_API_REVISION and REX_API_SHA256 in drivers/rex.env
#       from them, runs bin/fleet-selftest.sh, restores the old pin on red (or
#       interrupt). Never installs, updates, commits or restarts anything.
#
# Env (tests / unusual setups):
#   T3_BUMP_LOCAL_URL  local server base URL (default http://127.0.0.1:$T3_PORT)
#   T3_BUMP_HOSTS_FILE host list (default computers.md at the repo root)
#   T3_BUMP_SMOKE      smoke command for `to` (default bin/t3-smoke.sh)
#   T3_BUMP_HERDR_LATEST_URL  herdr release manifest (default https://herdr.dev/latest.json)
#   T3_BUMP_SELFTEST   test command for `herdr-to` (default bin/fleet-selftest.sh)
#
# Local version: GET <url>/.well-known/t3/environment (unauthenticated
# descriptor, serverVersion), else $T3CODE_HOME/userdata/server-runtime.json.
# No token is needed or read.

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="$KIT_ROOT/t3/t3.env"
# Placeholder so sourcing t3/t3.env never reads the keychain — no token is used.
export T3CODE_THREADS_TOKEN="${T3CODE_THREADS_TOKEN:-t3-bump-no-token-needed}"
# shellcheck source=../t3/t3.env
source "$ENV_FILE"

# shellcheck source=../drivers/_contract.sh
source "$KIT_ROOT/drivers/_contract.sh"
fleet_valid_port "$T3_PORT" || { echo "error: T3_PORT in t3/t3.env is not a valid port ('$T3_PORT')" >&2; exit 2; }
LOCAL_URL="${T3_BUMP_LOCAL_URL:-http://127.0.0.1:${T3_PORT}}"
LOCAL_URL="${LOCAL_URL%/}"
# The hook carries a port too: scheme://host[:port] only, and a port must be
# canonical decimal (same rule as t3-smoke.sh's SMOKE_PORT).
if [[ ! "$LOCAL_URL" =~ ^https?://([A-Za-z0-9.-]+|\[[0-9A-Fa-f:]+\])(:([^/]*))?$ ]] \
    || { [[ -n "${BASH_REMATCH[2]}" ]] && ! fleet_valid_port "${BASH_REMATCH[3]}"; }; then
    echo "error: T3_BUMP_LOCAL_URL must be scheme://host[:port] with a decimal port 1-65535, no leading zeros (got '$LOCAL_URL')" >&2
    exit 2
fi
# SMOKE_PORT is passed through to bin/t3-smoke.sh, which validates it the same way.
HOSTS_FILE="${T3_BUMP_HOSTS_FILE:-$KIT_ROOT/computers.md}"
SMOKE="${T3_BUMP_SMOKE:-$KIT_ROOT/bin/t3-smoke.sh}"
HERDR_ENV_FILE="$KIT_ROOT/drivers/herdr.env"
# shellcheck source=../drivers/herdr.env
source "$HERDR_ENV_FILE"
HERDR_LATEST_URL="${T3_BUMP_HERDR_LATEST_URL:-https://herdr.dev/latest.json}"
REX_ENV_FILE="$KIT_ROOT/drivers/rex.env"
# shellcheck source=../drivers/rex.env
source "$REX_ENV_FILE"
# Never let an inherited Rex context pick the server the pin is checked
# against (exactly as drivers/rex.sh does): REX_SERVER would make every
# no-`-S` rex call — the local-server check and rex-to — read whatever server
# it names (possibly a remote host) and report it as local. FOLLOWUP-1 B4.
unset REX_SERVER REX_SESSION REX_BLOCK REX_CLIENT
SELFTEST="${T3_BUMP_SELFTEST:-$KIT_ROOT/bin/fleet-selftest.sh}"

usage() { echo "usage: t3-bump.sh check | t3-bump.sh to <version> | t3-bump.sh herdr-to <version> | t3-bump.sh rex-to <version>" >&2; exit 2; }

# version_from_json — read serverVersion from a JSON document on stdin.
version_from_json() {
    python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("serverVersion") or "")
except Exception: print("")'
}

local_version() {
    local v=""
    v="$(curl -s --max-time 5 "$LOCAL_URL/.well-known/t3/environment" 2>/dev/null | version_from_json)"
    if [[ -z "$v" && -f "$T3CODE_HOME/userdata/server-runtime.json" ]]; then
        v="$(version_from_json < "$T3CODE_HOME/userdata/server-runtime.json")"
    fi
    echo "$v"
}

# vcmp A B — prints -1, 0 or 1 (numeric dotted compare; a pre-release tag
# sorts before its release).
vcmp() {
    python3 - "$1" "$2" <<'PY'
import re, sys
def key(v):
    core, _, pre = v.partition("-")
    nums = [int(x) if x.isdigit() else 0 for x in core.split(".")]
    return nums + [0] * (4 - len(nums)), (0 if pre else 1), pre
a, b = key(sys.argv[1]), key(sys.argv[2])
print((a > b) - (a < b))
PY
}

# remote_hosts — ssh targets from the hosts file's `SSH:` lines, e.g.
#   - **SSH:** `zach@nuc`
remote_hosts() {
    [[ -f "$HOSTS_FILE" ]] || return 0
    sed -n 's/^- \*\*SSH:\*\* `\([^`@ ]*@[^` ]*\)`.*/\1/p' "$HOSTS_FILE"
}

remote_version() {
    local host="$1"
    # Non-interactive-ready only: no password/passphrase prompt, short timeout.
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes "$host" \
        "curl -s --max-time 5 http://127.0.0.1:${T3_PORT}/.well-known/t3/environment 2>/dev/null; echo; cat ~/.t3/userdata/server-runtime.json 2>/dev/null" \
        2>/dev/null | python3 -c 'import json,sys
for line in sys.stdin.read().split("\n"):
    line = line.strip()
    if not line.startswith("{"): continue
    try:
        v = json.loads(line).get("serverVersion")
    except Exception:
        continue
    if v: print(v); break'
}

t3_check() {
    local pin="$T3_VERSION" local_v latest host rv rc=0 cmp
    local_v="$(local_version)"
    latest="$(npm view t3 dist-tags.latest 2>/dev/null || true)"
    echo "pin:           t3@${pin}  (t3/t3.env)"
    echo "local server:  ${local_v:-unknown}  ($LOCAL_URL)"
    echo "npm latest:    ${latest:-unknown}"
    while IFS= read -r host; do
        [[ -n "$host" ]] || continue
        rv="$(remote_version "$host" || true)"
        [[ -n "$rv" ]] && echo "remote $host:  $rv"
    done < <(remote_hosts)
    if [[ -z "$local_v" ]]; then
        echo "UNKNOWN: cannot read the local server's version ($LOCAL_URL/.well-known/t3/environment, $T3CODE_HOME/userdata/server-runtime.json) — is T3 Code running?"
        return 3
    fi
    cmp="$(vcmp "$local_v" "$pin")"
    if [[ "$cmp" == "0" ]]; then
        echo "OK: pin t3@${pin} matches the local server"
    elif [[ "$cmp" == "1" ]]; then
        echo "DRIFT: local server t3@${local_v} is AHEAD of pin t3@${pin} — run bin/t3-bump.sh to ${local_v} on a branch"
        rc=1
    else
        echo "DRIFT: local server t3@${local_v} is BEHIND pin t3@${pin} — update T3 Code, or pin back with bin/t3-bump.sh to ${local_v}"
        rc=1
    fi
    return "$rc"
}

# ── herdr ──
# herdr_local FIELD — the installed herdr's version | protocol | schema
# ('' when herdr is missing or the value cannot be read).
herdr_local() {
    command -v herdr >/dev/null 2>&1 || return 0
    case "$1" in
        version)  herdr --version 2>/dev/null | sed -n 's/^herdr //p' | head -1 || true ;;
        protocol) herdr status --json 2>/dev/null | python3 -c 'import json,sys
try: print(json.load(sys.stdin)["client"]["protocol"])
except Exception: print("")' || true ;;
        schema)   # hash the exact stdout bytes; nothing when there were none
            local f
            f="$(mktemp "${TMPDIR:-/tmp}/t3-bump-schema.XXXXXX")"
            herdr api schema --json > "$f" 2>/dev/null || true
            [[ -s "$f" ]] && shasum -a 256 < "$f" | cut -d' ' -f1
            rm -f "$f" ;;
    esac
    return 0
}

remote_herdr_version() {
    local host="$1"
    # Same non-interactive rule as remote_version. ~/.local/bin is where nuc
    # keeps its binary and is often missing from a non-interactive PATH.
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes "$host" \
        'for b in herdr "$HOME/.local/bin/herdr" /opt/homebrew/bin/herdr; do if command -v "$b" >/dev/null 2>&1; then "$b" --version; break; fi; done' \
        2>/dev/null | sed -n 's/^herdr \([0-9][0-9A-Za-z.-]*\)$/\1/p' | head -1
}

herdr_check() {
    local pin="$HERDR_VERSION" lv lp lsha latest host rv rc=0 cmp
    lv="$(herdr_local version)"
    lp="$(herdr_local protocol)"
    lsha="$(herdr_local schema)"
    [[ -n "$lv" ]] || lsha=""
    latest="$(curl -s --max-time 5 "$HERDR_LATEST_URL" 2>/dev/null | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("version") or "")
except Exception: print("")' || true)"
    echo "herdr pin:     herdr ${pin}, protocol ${HERDR_PROTOCOL}, schema ${HERDR_SCHEMA_SHA256:0:12}…  (drivers/herdr.env)"
    if [[ -n "$lv" ]]; then
        echo "herdr local:   herdr ${lv}, protocol ${lp:-unknown}, schema ${lsha:0:12}…  ($(command -v herdr))"
    else
        echo "herdr local:   not installed (no herdr on PATH)"
    fi
    echo "herdr latest:  ${latest:-unknown}  ($HERDR_LATEST_URL)"
    while IFS= read -r host; do
        [[ -n "$host" ]] || continue
        rv="$(remote_herdr_version "$host" || true)"
        [[ -n "$rv" ]] || continue
        echo "herdr remote $host:  $rv"
        if [[ "$rv" != "$pin" ]]; then
            echo "DRIFT: herdr on $host is ${rv}, pin is ${pin} — hold the host at the pin (computers.md)"
            rc=1
        fi
    done < <(remote_hosts)
    if [[ -n "$latest" ]] && [[ "$(vcmp "$latest" "$pin")" == "1" ]]; then
        echo "note: herdr ${latest} is released (pin ${pin}) — review it, then install it locally and run bin/t3-bump.sh herdr-to ${latest} on a branch"
    fi
    if [[ -z "$lv" ]]; then
        echo "UNKNOWN: herdr is not installed locally — cannot compare with pin herdr ${pin}"
        [[ $rc -eq 1 ]] && return 1
        return 3
    fi
    if [[ "$lv" == "$pin" && "$lp" == "$HERDR_PROTOCOL" && "$lsha" == "$HERDR_SCHEMA_SHA256" ]]; then
        [[ $rc -eq 0 ]] && echo "OK: pin herdr ${pin} matches the local binary (version, protocol, schema)"
    else
        cmp="$(vcmp "$lv" "$pin")"
        if [[ "$cmp" == "1" ]]; then
            echo "DRIFT: local herdr ${lv} is AHEAD of pin herdr ${pin} — run bin/t3-bump.sh herdr-to ${lv} on a branch"
        elif [[ "$cmp" == "-1" ]]; then
            echo "DRIFT: local herdr ${lv} is BEHIND pin herdr ${pin} — install herdr ${pin}, or pin back with bin/t3-bump.sh herdr-to ${lv}"
        else
            echo "DRIFT: local herdr ${lv} matches the pinned version but protocol ${lp:-unknown} / schema ${lsha:0:12}… differ from the pin — the binary is not the one pinned; reinstall, or re-pin with bin/t3-bump.sh herdr-to ${lv}"
        fi
        rc=1
    fi
    return "$rc"
}


# ── rex ──
# rex_read — fill REX_* facts from the resolved CLI and the target server.
# REX_B (path, '' = no CLI), REX_ADDR ('' = local), REX_ADDR_OK, REX_CV /
# REX_CA (CLI version / API revision), REX_SV / REX_SA (server; '' when not
# reachable), REX_SRC (server rc), REX_FP (API fingerprint), REX_HS
# (program_status present: yes/no/'').
rex_read() {
    REX_B="" REX_ADDR="" REX_ADDR_OK=1 REX_CV="" REX_CA="" REX_SV="" REX_SA="" REX_SRC=0 REX_FP="" REX_HS=""
    REX_B="$(rex_resolve_bin)" || { REX_B=""; return 0; }
    REX_ADDR="$(rex_server_address 2>/dev/null)" || { REX_ADDR_OK=0; REX_ADDR=""; }
    local v s l
    v="$("$REX_B" version --json 2>/dev/null)" || v=""
    REX_CV="$(python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("rex_version") or "")
except Exception: print("")' <<<"$v")"
    REX_CA="$(python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("api_revision") or "")
except Exception: print("")' <<<"$v")"
    [[ $REX_ADDR_OK -eq 1 ]] || return 0
    local -a srv=(--autostart=false)
    [[ -n "$REX_ADDR" ]] && srv+=(-S "$REX_ADDR")
    s="$("$REX_B" "${srv[@]}" api call server.version 2>/dev/null)" || REX_SRC=$?
    if [[ $REX_SRC -ne 0 ]]; then
        [[ $REX_SRC -eq 4 ]] && return 0
        s="$("$REX_B" "${srv[@]}" whoami --json 2>/dev/null)" || return 0
        REX_SRC=0
    fi
    REX_SV="$(python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("rex_version") or "")
except Exception: print("")' <<<"$s")"
    REX_SA="$(python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("api_revision") or "")
except Exception: print("")' <<<"$s")"
    l="$("$REX_B" "${srv[@]}" api list --json 2>/dev/null)" || l=""
    if [[ -n "$l" ]]; then
        REX_FP="$(rex_api_fingerprint <<<"$l" 2>/dev/null)" || REX_FP=""
        if grep -q '"com.superlogical.terminal.program_status"' <<<"$l"; then REX_HS=yes; else REX_HS=no; fi
    fi
}

# rex_check — returns 0 ok, 1 drift, 3 unknown, 4 skipped (no rex CLI: prints nothing).
rex_check() {
    local rc=0 where
    rex_read
    [[ -n "$REX_B" ]] || return 4
    where="${REX_ADDR:-local Rex server}"
    echo "rex pin:       rex ${REX_VERSION} (CLI API revision ${REX_CLI_API_REVISION}), program_status known from API revision ${REX_MIN_STATUS_API_REVISION}, API sha ${REX_API_SHA256:0:12}…  (drivers/rex.env)"
    echo "rex CLI:       rex ${REX_CV:-unknown} (API revision ${REX_CA:-unknown})  ($REX_B)"
    if [[ $REX_ADDR_OK -ne 1 ]]; then
        echo "UNKNOWN: FLEET_REX_SERVER='${FLEET_REX_SERVER:-}' is not a local unix:// server — remote Rex hosts are not supported yet (LYS-725 phase 2)"
        rc=3
    elif [[ -z "$REX_SV" ]]; then
        echo "rex server:    not reachable ($where)"
        echo "UNKNOWN: the Rex server is not running or not answering ($where) — open Rex; this script never starts it"
        rc=3
    else
        echo "rex server:    rex ${REX_SV} (API revision ${REX_SA:-unknown}), program_status ${REX_HS:-unknown}, API sha ${REX_FP:0:12}…  ($where)"
    fi
    if [[ "$REX_CV" != "$REX_VERSION" || "$REX_CA" != "$REX_CLI_API_REVISION" ]]; then
        local c
        c="$(rex_vcmp "${REX_CV:-0}" "$REX_VERSION" 2>/dev/null || echo 0)"
        if [[ "$c" == "1" ]]; then
            echo "DRIFT: rex CLI ${REX_CV} is AHEAD of pin rex ${REX_VERSION} — restart the Rex server onto it, then run bin/t3-bump.sh rex-to ${REX_CV} on a branch"
        else
            echo "DRIFT: rex CLI ${REX_CV:-unknown} (API ${REX_CA:-?}) differs from pin rex ${REX_VERSION} (API ${REX_CLI_API_REVISION})"
        fi
        rc=1
    fi
    if [[ -n "$REX_SV" ]]; then
        if [[ -n "$REX_CV" && "$REX_SV" != "$REX_CV" ]]; then
            if [[ "$(rex_vcmp "$REX_SV" "$REX_CV")" == "-1" ]]; then
                echo "DRIFT: the Rex server runs rex ${REX_SV}, OLDER than the CLI rex ${REX_CV} — the app updated the CLI but the server keeps its build until restarted (Rex > Settings > Server, or quit and reopen Rex; ends running sessions)"
            else
                echo "DRIFT: the Rex server runs rex ${REX_SV}, the CLI is rex ${REX_CV}"
            fi
            rc=1
        fi
        if [[ "$REX_HS" == no ]]; then
            echo "DRIFT: the Rex server (API revision ${REX_SA:-?}) has no program_status method (lowest revision known to have it: ${REX_MIN_STATUS_API_REVISION}) — fleet state reads only working/dead; restart it onto the current build"
            rc=1
        fi
        if [[ -n "$REX_FP" && "$REX_FP" != "$REX_API_SHA256" ]]; then
            echo "DRIFT: the Rex server's API fingerprint ${REX_FP:0:12}… differs from the pin ${REX_API_SHA256:0:12}… — review drivers/rex.sh against it, then bin/t3-bump.sh rex-to <version>"
            rc=1
        fi
        # The server answered server.version but its API list could not be
        # read: program_status and the fingerprint are unchecked, so this is
        # UNKNOWN, never OK (FOLLOWUP-1 B5). Drift found above still wins.
        if [[ -z "$REX_HS" || -z "$REX_FP" ]]; then
            echo "UNKNOWN: could not read the Rex server's API list ($where) — program_status and the API fingerprint are unchecked"
            [[ $rc -eq 0 ]] && rc=3
        fi
    fi
    [[ $rc -eq 0 ]] && echo "OK: pin rex ${REX_VERSION} matches the CLI and the server (version, API revision, program_status, API fingerprint)"
    return "$rc"
}

cmd_check() {
    local t3rc=0 hrc=0 rrc=0 drift=() unknown=()
    t3_check || t3rc=$?
    echo
    herdr_check || hrc=$?
    # Captured in a variable (no temp file, FOLLOWUP-1 B3) so an absent rex
    # (rc 4) prints nothing at all.
    local rex_out
    rex_out="$(rex_check)" || rrc=$?
    if [[ $rrc -ne 4 ]]; then echo; printf '%s\n' "$rex_out"; fi
    [[ $t3rc -eq 1 ]] && drift+=(t3)
    [[ $hrc -eq 1 ]] && drift+=(herdr)
    [[ $rrc -eq 1 ]] && drift+=(rex)
    [[ $t3rc -eq 3 ]] && unknown+=(t3)
    [[ $hrc -eq 3 ]] && unknown+=(herdr)
    [[ $rrc -eq 3 ]] && unknown+=(rex)
    echo
    if [[ ${#drift[@]} -gt 0 ]]; then
        echo "RESULT: DRIFT in ${drift[*]}$([[ ${#unknown[@]} -gt 0 ]] && echo "; version unknown for ${unknown[*]}") — see the DRIFT lines above"
        return 1
    fi
    if [[ ${#unknown[@]} -gt 0 ]]; then
        echo "RESULT: no drift seen, but the local version is UNKNOWN for ${unknown[*]} — see the UNKNOWN lines above"
        return 3
    fi
    if [[ $rrc -eq 4 ]]; then
        echo "RESULT: OK — t3 and herdr match their pins"
    else
        echo "RESULT: OK — t3, herdr and rex match their pins"
    fi
    return 0
}

set_herdr_pin() {   # set_herdr_pin VERSION PROTOCOL SCHEMA — rewrite drivers/herdr.env.
    local tmp
    tmp="$(mktemp "${HERDR_ENV_FILE}.XXXXXX")"
    sed -e "s/^HERDR_VERSION=.*/HERDR_VERSION=$1/" \
        -e "s/^HERDR_PROTOCOL=.*/HERDR_PROTOCOL=$2/" \
        -e "s/^HERDR_SCHEMA_SHA256=.*/HERDR_SCHEMA_SHA256=$3/" "$HERDR_ENV_FILE" > "$tmp"
    if ! grep -qx "HERDR_VERSION=$1" "$tmp" || ! grep -qx "HERDR_PROTOCOL=$2" "$tmp" \
        || ! grep -qx "HERDR_SCHEMA_SHA256=$3" "$tmp"; then
        rm -f "$tmp"; echo "error: could not rewrite the pin in $HERDR_ENV_FILE" >&2; exit 1
    fi
    mv "$tmp" "$HERDR_ENV_FILE"
}

cmd_herdr_to() {
    local new="$1" lv lp lsha restored=0
    local old_v="$HERDR_VERSION" old_p="$HERDR_PROTOCOL" old_s="$HERDR_SCHEMA_SHA256"
    [[ "$new" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || { echo "error: not a herdr version: '$new'" >&2; exit 2; }
    lv="$(herdr_local version)"
    if [[ "$lv" != "$new" ]]; then
        echo "error: the installed herdr is '${lv:-none}', not ${new} — install herdr ${new} locally first; the pin is taken from the installed binary. Pin unchanged (herdr ${old_v})." >&2
        exit 1
    fi
    lp="$(herdr_local protocol)"
    lsha="$(herdr_local schema)"
    [[ "$lp" =~ ^[0-9]+$ && "$lsha" =~ ^[0-9a-f]{64}$ ]] \
        || { echo "error: could not read protocol ('$lp') / schema hash ('$lsha') from the installed herdr — pin unchanged" >&2; exit 1; }
    restore_herdr() {
        [[ $restored == 1 ]] && return 0
        restored=1
        set_herdr_pin "$old_v" "$old_p" "$old_s"
        echo "restored: drivers/herdr.env pins herdr ${old_v} (protocol ${old_p})" >&2
    }
    trap 'restore_herdr; exit 130' INT TERM
    echo "pin: herdr ${old_v} (protocol ${old_p}) -> herdr ${new} (protocol ${lp}, schema ${lsha:0:12}…) (drivers/herdr.env)" >&2
    set_herdr_pin "$new" "$lp" "$lsha"
    echo "self-test: $SELFTEST" >&2
    if ! "$SELFTEST" >&2; then
        echo "RED: the self-test failed with herdr ${new} pinned." >&2
        echo "  Diff src/api/schema/ and src/cli/ between upstream tags v${old_v} and v${new} (github.com/herdrdev/herdr), port drivers/herdr.sh, then retry." >&2
        restore_herdr
        trap - INT TERM
        exit 1
    fi
    trap - INT TERM
    cat <<EOF
GREEN: drivers/herdr.env now pins herdr ${new} (protocol ${lp}) — uncommitted.
The self-test exercises drivers/herdr.sh against a STUB herdr only. Before relying on it:
  1. Re-verify the state mapping table in drivers/herdr.sh against upstream v${new}
     (src/detect/mod.rs full_lifecycle_hook_authority, src/integration/*, AgentStatus).
  2. One live spawn -> state -> prompt -> kill in a scratch session (FLEET_HERDR_SESSION=fleet-dev-…).
  3. Move each remote host to herdr ${new} and keep it held there (computers.md), then
     confirm with: bin/t3-bump.sh check
  4. Commit on a feature branch (e.g. fix(fleet): pin herdr ${new}) and open a PR — never on main.
EOF
}


set_rex_pin() {   # set_rex_pin VERSION API SHA — rewrite drivers/rex.env.
    local tmp
    tmp="$(mktemp "${REX_ENV_FILE}.XXXXXX")"
    sed -e "s/^REX_VERSION=.*/REX_VERSION=$1/" \
        -e "s/^REX_CLI_API_REVISION=.*/REX_CLI_API_REVISION=$2/" \
        -e "s/^REX_API_SHA256=.*/REX_API_SHA256=$3/" "$REX_ENV_FILE" > "$tmp"
    if ! grep -qx "REX_VERSION=$1" "$tmp" || ! grep -qx "REX_CLI_API_REVISION=$2" "$tmp" \
        || ! grep -qx "REX_API_SHA256=$3" "$tmp"; then
        rm -f "$tmp"; echo "error: could not rewrite the pin in $REX_ENV_FILE" >&2; exit 1
    fi
    mv "$tmp" "$REX_ENV_FILE"
}

cmd_rex_to() {
    local new="$1" restored=0
    local old_v="$REX_VERSION" old_a="$REX_CLI_API_REVISION" old_s="$REX_API_SHA256"
    [[ "$new" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || { echo "error: not a rex version: '$new'" >&2; exit 2; }
    rex_read
    [[ -n "$REX_B" ]] || { echo "error: no rex CLI found (rex_resolve_bin) — pin unchanged (rex ${old_v})" >&2; exit 1; }
    if [[ "$REX_CV" != "$new" ]]; then
        echo "error: the rex CLI is '${REX_CV:-unknown}', not ${new} — let Rex update first; the pin is taken from the installed CLI and the running server. Pin unchanged (rex ${old_v})." >&2
        exit 1
    fi
    if [[ "$REX_SV" != "$new" ]]; then
        echo "error: the Rex server (${REX_ADDR:-local}) runs '${REX_SV:-not reachable}', not ${new} — restart it onto ${new} first (the API fingerprint is taken from it). Pin unchanged (rex ${old_v})." >&2
        exit 1
    fi
    [[ "$REX_CA" =~ ^[0-9]+$ && "$REX_FP" =~ ^[0-9a-f]{64}$ ]] \
        || { echo "error: could not read the CLI API revision ('$REX_CA') / server API fingerprint ('$REX_FP') — pin unchanged" >&2; exit 1; }
    [[ "$REX_HS" != no ]] || echo "warn: the server has no program_status method — fleet state will read only working/dead" >&2
    restore_rex() {
        [[ $restored == 1 ]] && return 0
        restored=1
        set_rex_pin "$old_v" "$old_a" "$old_s"
        echo "restored: drivers/rex.env pins rex ${old_v} (API revision ${old_a})" >&2
    }
    trap 'restore_rex; exit 130' INT TERM
    echo "pin: rex ${old_v} (API ${old_a}) -> rex ${new} (API ${REX_CA}, sha ${REX_FP:0:12}…) (drivers/rex.env)" >&2
    set_rex_pin "$new" "$REX_CA" "$REX_FP"
    echo "self-test: $SELFTEST" >&2
    if ! "$SELFTEST" >&2; then
        echo "RED: the self-test failed with rex ${new} pinned. Compare \`rex api describe\` of the methods in REX_API_METHODS (drivers/_contract.sh) between the builds, port drivers/rex.sh, then retry." >&2
        restore_rex
        trap - INT TERM
        exit 1
    fi
    trap - INT TERM
    cat <<EOF
GREEN: drivers/rex.env now pins rex ${new} (API revision ${REX_CA}) — uncommitted.
The self-test exercises drivers/rex.sh against a STUB rex only. Before relying on it:
  1. Re-verify the state mapping table in drivers/rex.sh (program_status / process output, OSC 7501 states).
  2. One live spawn -> state -> prompt -> kill against a PRIVATE server
     (rex server run --listen unix://<tmp>/rex.sock ...; FLEET_REX_SERVER=unix://<tmp>/rex.sock).
  3. Commit on a feature branch (e.g. fix(fleet): pin rex ${new}) and open a PR — never on main.
EOF
}

set_pin() {   # set_pin VERSION — rewrite the T3_VERSION= line in place.
    local tmp
    tmp="$(mktemp "${ENV_FILE}.XXXXXX")"
    sed "s/^T3_VERSION=.*/T3_VERSION=$1/" "$ENV_FILE" > "$tmp"
    grep -qx "T3_VERSION=$1" "$tmp" || { rm -f "$tmp"; echo "error: could not rewrite T3_VERSION in $ENV_FILE" >&2; exit 1; }
    mv "$tmp" "$ENV_FILE"
}

cmd_to() {
    local new="$1" old="$T3_VERSION" restored=0
    [[ "$new" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || { echo "error: not a t3 version: '$new'" >&2; exit 2; }
    if ! npm view "t3@${new}" version >/dev/null 2>&1; then
        echo "error: t3@${new} is not published on npm — pin unchanged (t3@${old})" >&2
        exit 1
    fi
    restore() {
        [[ $restored == 1 ]] && return 0
        restored=1
        set_pin "$old"
        echo "restored: T3_VERSION=$old in t3/t3.env" >&2
    }
    trap 'restore; exit 130' INT TERM
    echo "pin: t3@${old} -> t3@${new} (t3/t3.env)" >&2
    set_pin "$new"
    echo "smoke: $SMOKE (scratch t3@${new} server, temp base-dir)" >&2
    if ! "$SMOKE"; then
        echo "RED: smoke failed against t3@${new}." >&2
        echo "  Diff packages/contracts/src/{environment,orchestrationV2,rpc,project}.ts between upstream tags v${old} and v${new} (github.com/pingdotgg/t3code); port t3/ws-client.mjs, then retry." >&2
        restore
        trap - INT TERM
        exit 1
    fi
    trap - INT TERM
    cat <<EOF
GREEN: t3@${new} passes bin/t3-smoke.sh; t3/t3.env now pins T3_VERSION=${new} (uncommitted).
Remaining manual steps (this script does none of them):
  1. Re-mint the dispatch token with the new CLI:  bin/t3-serve.sh token --store
     (a token minted by another t3 version is rejected: HTTP 401 invalid_credential).
  2. Restart each remote T3 server onto t3@${new} (computers.md; e.g. nuc's t3code.service),
     then confirm with: bin/t3-bump.sh check
  3. Update the "Verified against" header in t3/ws-client.mjs and the dates in t3/t3.env,
     computers.md if they changed.
  4. Commit on a feature branch (e.g. fix(t3): pin t3@${new}) and open a PR — never on main.
EOF
}

case "${1:-}" in
    check)    [[ $# -eq 1 ]] || usage; cmd_check ;;
    to)       [[ $# -eq 2 ]] || usage; cmd_to "$2" ;;
    herdr-to) [[ $# -eq 2 ]] || usage; cmd_herdr_to "$2" ;;
    rex-to)   [[ $# -eq 2 ]] || usage; cmd_rex_to "$2" ;;
    *)        usage ;;
esac
