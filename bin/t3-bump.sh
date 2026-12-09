#!/usr/bin/env bash
#
# t3-bump.sh — keep the T3 pin (t3/t3.env T3_VERSION) in step with the T3 Code
# servers the fleet dispatches to, the herdr pin (drivers/herdr.env) in
# step with the herdr installed on each host, and the Rex compatibility record
# (drivers/rex.env: API fingerprint + program_status; no version pin, LYS-727)
# in step with the local Rex server. The T3 desktop app auto-updates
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
#       rex (LYS-725, LYS-727; skipped without a word when no rex CLI
#       resolves — see rex_resolve_bin in drivers/_contract.sh): prints the
#       record, the CLI's version / API revision, and the local Rex server's
#       version / API revision / program_status / API fingerprint (server:
#       FLEET_REX_SERVER, a unix:// address, else the local server; never a
#       remote host). rex drift = server without program_status, or server
#       API fingerprint != drivers/rex.env. Versions are information only (Rex
#       Beta updates itself daily): a CLI or server version other than the one
#       recorded, or a server older than its CLI, is a `note:` line and never
#       changes the exit code.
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
#   t3-bump.sh rex-verify
#       Live contract probe (LYS-788) against the Rex server the driver would
#       use: the local one, or FLEET_REX_SERVER when it names a unix://
#       address (a remote one is refused with one line; so is a server that
#       does not answer — every call passes --autostart=false, so it never
#       starts one). It creates ONE throwaway session labelled
#       fleet-verify/<random> (never focused; cwd a fresh temp directory; no
#       agent CLI, model, task data, worktree or branch) running a trivial
#       /bin/sh script inside the driver's own launch wrapper. The script
#       emits the OSC 7501 reports the fleet relies on — working on stdout as
#       Pi does, blocked and done through drivers/rex-status.sh as claude's
#       hooks do — and answers input. The probe then runs every operation the
#       driver performs, through bin/fleet-ctl.sh -> drivers/rex.sh wherever
#       that needs no worktree or agent (state, output, prompt, kill, with a
#       launch record in a private temp FLEET_REX_STATE_DIR), and prints one
#       `ok:` or `FAIL:` line per operation, naming the method and expected
#       against seen. Afterwards (success, failure, INT or TERM) the session,
#       the launch record and the temp directory are removed. Exit 0 only
#       when every operation behaved as the driver expects; 1 on any FAIL; 3
#       when it cannot probe (no rex CLI, remote FLEET_REX_SERVER, server not
#       answering). An API fingerprint other than drivers/rex.env's is a
#       `note:` here, not a FAIL: the probe is what makes a refresh safe.
#       FLEET_REX_VERIFY_WAIT (seconds, default 15) bounds each wait.
#       The label is never one `rex ls` already shows (up to 3 nonces, then
#       exit 3, nothing created); cleanup's fallback by label (when `rex new`
#       returned no id) only touches a session that was not listed before
#       `rex new`, and the temp directory is deleted only when it is exactly
#       the rex-verify.XXXXXX directory this run made (FOLLOWUP-1). An
#       unreadable session list or a relative TMPDIR -> exit 3 before anything
#       is created; anything cleanup could not remove (the session, the temp
#       directory) is named in the summary and the run never PASSes
#       (FOLLOWUP-2).
#       FLEET_REX_VERIFY_NONCES (tests only): the candidate nonces, in order.
#   t3-bump.sh rex-refresh
#       Re-takes the Rex compatibility record after a real API change (REX API
#       DRIFT, once drivers/rex.sh is ported). Runs `rex-verify` FIRST and
#       touches nothing unless every operation passes (no flag skips it).
#       Then reads the API fingerprint,
#       version and API revision from the reachable local Rex server, rewrites
#       REX_API_SHA256, REX_VERIFIED_VERSION and REX_VERIFIED_API_REVISION in
#       drivers/rex.env, runs bin/fleet-selftest.sh, restores the old file on
#       red (or interrupt). No version argument: whatever build is running is
#       recorded. Refuses (file unchanged) when the probe fails or the server
#       or its API list cannot be read. Never installs, updates, commits or
#       restarts anything.
#
# Env (tests / unusual setups):
#   T3_BUMP_LOCAL_URL  local server base URL (default http://127.0.0.1:$T3_PORT)
#   T3_BUMP_HOSTS_FILE host list (default computers.md at the repo root)
#   T3_BUMP_SMOKE      smoke command for `to` (default bin/t3-smoke.sh)
#   T3_BUMP_HERDR_LATEST_URL  herdr release manifest (default https://herdr.dev/latest.json)
#   T3_BUMP_SELFTEST   test command for `herdr-to` / `rex-refresh` (default bin/fleet-selftest.sh)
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
# no-`-S` rex call — the local-server check and rex-refresh — read whatever server
# it names (possibly a remote host) and report it as local. FOLLOWUP-1 B4.
unset REX_SERVER REX_SESSION REX_BLOCK REX_CLIENT
SELFTEST="${T3_BUMP_SELFTEST:-$KIT_ROOT/bin/fleet-selftest.sh}"

usage() { echo "usage: t3-bump.sh check | t3-bump.sh to <version> | t3-bump.sh herdr-to <version> | t3-bump.sh rex-verify | t3-bump.sh rex-refresh" >&2; exit 2; }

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
# Drift is only what breaks the driver: no program_status, or an API
# fingerprint other than drivers/rex.env's. Versions are `note:` lines
# (LYS-727): Rex Beta updates itself daily, so "the version moved" carries no
# signal by itself and must not share a channel with a real break.
rex_check() {
    local rc=0 where
    rex_read
    [[ -n "$REX_B" ]] || return 4
    where="${REX_ADDR:-local Rex server}"
    echo "rex record:    API sha ${REX_API_SHA256:0:12}…, last verified with rex ${REX_VERIFIED_VERSION} (API revision ${REX_VERIFIED_API_REVISION}), program_status known from API revision ${REX_MIN_STATUS_API_REVISION}  (drivers/rex.env)"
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
    # Information only — never drift, never the exit code.
    if [[ "$REX_CV" != "$REX_VERIFIED_VERSION" || "$REX_CA" != "$REX_VERIFIED_API_REVISION" ]]; then
        echo "note: the rex CLI is rex ${REX_CV:-unknown} (API revision ${REX_CA:-unknown}); drivers/rex.env was last verified with rex ${REX_VERIFIED_VERSION} (API revision ${REX_VERIFIED_API_REVISION}) — information only, the API fingerprint is the check"
    fi
    if [[ -n "$REX_SV" ]]; then
        if [[ -n "$REX_CV" ]] && [[ "$(rex_vcmp "$REX_SV" "$REX_CV" 2>/dev/null)" == "-1" ]]; then
            echo "note: the Rex server runs rex ${REX_SV}, older than the CLI rex ${REX_CV} — restart Rex from the app (Settings > Server, or quit and reopen; ends running sessions) between dispatches to pick up the update"
        elif [[ "$REX_SV" != "$REX_VERIFIED_VERSION" ]]; then
            echo "note: the Rex server runs rex ${REX_SV}; drivers/rex.env was last verified with rex ${REX_VERIFIED_VERSION} — information only"
        fi
        if [[ "$REX_HS" == no ]]; then
            echo "DRIFT: the Rex server (API revision ${REX_SA:-?}) has no program_status method (lowest revision known to have it: ${REX_MIN_STATUS_API_REVISION}) — fleet state reads only working/dead; restart it onto the current build"
            rc=1
        fi
        if [[ -n "$REX_FP" && "$REX_FP" != "$REX_API_SHA256" ]]; then
            echo "DRIFT: the Rex server's API fingerprint ${REX_FP:0:12}… differs from drivers/rex.env ${REX_API_SHA256:0:12}… — a method the driver calls was removed or its inputs changed; review drivers/rex.sh against it, then bin/t3-bump.sh rex-refresh on a branch"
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
    [[ $rc -eq 0 ]] && echo "OK: the Rex server has program_status and its API fingerprint matches drivers/rex.env (${REX_API_SHA256:0:12}…); versions are information only"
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


# ── rex-verify (LYS-788) ──
# The script the probe session runs, as /bin/sh -c SCRIPT fleet-verify-probe
# NONCE. It stands in for the agent: no CLI, no model, no task data. Steps:
# 300 numbered lines (so the first scroll off any screen), its cwd and pid
# (via a child's PPID), bracketed paste on, a root `working` report on stdout
# (the way Pi reports), PROBE-READY; then it answers, in order: one pasted
# turn (multi-line, must arrive bracketed as ONE turn) -> PROBE-ACK and a
# `blocked` report through the driver's own hook (drivers/rex-status.sh
# permission, the claude path); a bare Enter -> PROBE-KEY and `done` through
# the hook (stop); `probe-exit NONCE` typed by terminal.write -> PROBE-BYE,
# exit 42. Anything unexpected prints PROBE-UNEXPECTED and exits non-zero.
REX_VERIFY_SCRIPT='stty -echo 2>/dev/null
ESC=$(printf "\033")
n=1
while [ "$n" -le 300 ]; do printf "PROBE-LINE-%04d\n" "$n"; n=$((n + 1)); done
printf "PROBE-CWD:%s\n" "$(pwd -P)"
/bin/sh -c "printf \"PROBE-PID:%s\\n\" \"\$PPID\""
printf "\033[?2004h"
printf "\033]7501;state=working:app=fleet-verify\033\\\\"
printf "PROBE-READY\n"
IFS= read -r line || exit 3
turn=$line; lines=1
while :; do
    case "$line" in *"${ESC}[201~"*) break ;; esac
    [ "$lines" -lt 20 ] || break
    IFS= read -r line || exit 3
    turn="$turn
$line"; lines=$((lines + 1))
done
case "$turn" in "${ESC}[200~"*"${ESC}[201~"*) br=yes ;; *) br=no ;; esac
case "$turn" in *"probe-turn-1 $1"*"probe-turn-2 $1"*) m=yes ;; *) m=no ;; esac
printf "PROBE-ACK:bracketed=%s:lines=%s:match=%s\n" "$br" "$lines" "$m"
if [ -n "${FLEET_REX_HOOK:-}" ]; then
    printf "{\"tool_name\":\"fleet-verify\"}" | "$FLEET_REX_HOOK" permission
else
    printf "PROBE-NOHOOK\n"
fi
printf "PROBE-BLOCKED\n"
IFS= read -r key || exit 3
if [ -n "$key" ]; then printf "PROBE-UNEXPECTED: input while blocked\n"; exit 4; fi
printf "PROBE-KEY:empty=yes\n"
printf "{\"last_assistant_message\":\"fleet-verify probe done\"}" | "${FLEET_REX_HOOK:-true}" stop
printf "PROBE-DONE\n"
IFS= read -r bye || exit 3
case "$bye" in "probe-exit $1") printf "PROBE-BYE\n"; exit 42 ;; esac
printf "PROBE-UNEXPECTED: %s\n" "$bye"
exit 5'

# The operations, in the order they run. Each prints exactly one ok:/FAIL:
# line; when an operation cannot run because an earlier one failed, its FAIL
# line says so.
REX_VERIFY_OPS=(server.version api.list session.create process.running format.screen format.scrollback
    status.working prompt status.blocked prompt.refused send-key status.done write process.exit
    format.after-exit kill session.destroy state.after-kill)

PV_SID="" PV_BID="" PV_LABEL="" PV_TMP="" PV_TMP_MADE="" PV_DONE="" PV_FAILS=0 PV_CLEANED=0 PV_LEFT=""
PV_PRE_OK=0 PV_PRE_IDS="" PV_NEW_TRIED=0
PV_RC=0 PV_OUT="" PV_ERR=""
pv_ok()   { PV_DONE="$PV_DONE $1 "; echo "ok:   $1 — $2"; }
pv_fail() { PV_DONE="$PV_DONE $1 "; PV_FAILS=$((PV_FAILS + 1)); echo "FAIL: $1 — $2"; }
# pv_skip_rest WHY — a FAIL line for every operation not reported yet.
pv_skip_rest() {
    local op
    for op in "${REX_VERIFY_OPS[@]}"; do
        [[ "$PV_DONE" == *" $op "* ]] || pv_fail "$op" "not run: $1"
    done
}
# pv_rx ARGS... — rex --autostart=false [-S server] ARGS; PV_RC/PV_OUT/PV_ERR.
pv_rx() {
    local errf=""
    PV_RC=0
    # FOLLOWUP-1: never run with an unchecked stderr path (a failed mktemp
    # would leave it empty, or put it at /rx.* when PV_TMP is empty).
    [[ -n "$PV_TMP" && -d "$PV_TMP" ]] && errf="$(mktemp "$PV_TMP/rx.XXXXXX" 2>/dev/null)" || errf=""
    if [[ -z "$errf" || ! -f "$errf" ]]; then
        PV_RC=125 PV_OUT="" PV_ERR="rex-verify: cannot create a temp file in '${PV_TMP}'"; return 0
    fi
    if [[ -n "$REX_ADDR" ]]; then
        PV_OUT="$("$REX_B" --autostart=false -S "$REX_ADDR" "$@" 2>"$errf")" || PV_RC=$?
    else
        PV_OUT="$("$REX_B" --autostart=false "$@" 2>"$errf")" || PV_RC=$?
    fi
    PV_ERR="$(tr '\n' ' ' < "$errf")"
    rm -f "$errf"
}
# pv_ctl OP ARGS... — bin/fleet-ctl.sh (-> drivers/rex.sh) with the probe's
# own launch-record directory and the CLI the probe resolved; PV_RC/PV_OUT/PV_ERR.
pv_ctl() {
    local errf=""
    PV_RC=0
    [[ -n "$PV_TMP" && -d "$PV_TMP" ]] && errf="$(mktemp "$PV_TMP/ctl.XXXXXX" 2>/dev/null)" || errf=""
    if [[ -z "$errf" || ! -f "$errf" ]]; then
        PV_RC=125 PV_OUT="" PV_ERR="rex-verify: cannot create a temp file in '${PV_TMP}'"; return 0
    fi
    PV_OUT="$(env FLEET_REX_BIN="$REX_B" FLEET_REX_STATE_DIR="$PV_TMP/state" FLEET_REX_OUTPUT_LINES=0 \
        "$KIT_ROOT/bin/fleet-ctl.sh" "$@" 2>"$errf")" || PV_RC=$?
    PV_ERR="$(tr '\n' ' ' < "$errf")"
    rm -f "$errf"
}
pv_handle() { echo "rex:${PV_SID}/${PV_BID}/${PV_PID}${REX_ADDR:+@$REX_ADDR}"; }
# pv_wait_screen TEXT — poll the driver's `output` until TEXT appears.
pv_wait_screen() {
    local i
    for ((i = 0; i < PV_TRIES; i++)); do
        pv_ctl output "$(pv_handle)"
        [[ $PV_RC -eq 0 ]] && grep -qF -- "$1" <<<"$PV_OUT" && return 0
        sleep 0.25
    done
    return 1
}
# pv_wait_state WORD — poll the driver's `state` until it says WORD; PV_SEEN = last word.
PV_SEEN=""
pv_wait_state() {
    local i
    for ((i = 0; i < PV_TRIES; i++)); do
        pv_ctl state "$(pv_handle)"
        PV_SEEN="${PV_OUT:-<nothing, exit $PV_RC: $PV_ERR>}"
        [[ $PV_RC -eq 0 && "$PV_OUT" == "$1" ]] && return 0
        sleep 0.25
    done
    return 1
}
# pv_records — the block's raw OSC 7501 records as "state[:id]" words.
pv_records() {
    pv_rx block call -s "session:$PV_SID" -b "block:$PV_BID" program_status
    [[ $PV_RC -eq 0 ]] || { echo "<program_status exit $PV_RC: $PV_ERR>"; return 0; }
    python3 -c 'import json,sys
try: recs = json.load(sys.stdin).get("records")
except Exception: recs = None
if not isinstance(recs, list): print("<unreadable>"); sys.exit(0)
print(" ".join(str(r.get("state")) + (":" + str(r["id"]) if r.get("id") else "") for r in recs if isinstance(r, dict)) or "<no records>")' <<<"$PV_OUT"
}
# pv_rx_ls — `rex ls --json` with stderr discarded: no temp file, so it works
# when none can be made (FOLLOWUP-2). Sets PV_RC / PV_OUT.
pv_rx_ls() {
    PV_RC=0
    if [[ -n "$REX_ADDR" ]]; then
        PV_OUT="$("$REX_B" --autostart=false -S "$REX_ADDR" ls --json 2>/dev/null)" || PV_RC=$?
    else
        PV_OUT="$("$REX_B" --autostart=false ls --json 2>/dev/null)" || PV_RC=$?
    fi
}
# pv_rx_kill SID — `rex kill session:SID`, stderr captured into PV_ERR through
# the command substitution (stdout discarded), never through a file.
pv_rx_kill() {
    PV_RC=0
    if [[ -n "$REX_ADDR" ]]; then
        PV_ERR="$("$REX_B" --autostart=false -S "$REX_ADDR" kill "session:$1" 2>&1 >/dev/null)" || PV_RC=$?
    else
        PV_ERR="$("$REX_B" --autostart=false kill "session:$1" 2>&1 >/dev/null)" || PV_RC=$?
    fi
    PV_ERR="$(tr '\n' ' ' <<<"$PV_ERR")"
}
# pv_left WHAT — record something cleanup could not remove; the summary names
# it and the run cannot PASS.
pv_left() { PV_LEFT="${PV_LEFT:+$PV_LEFT; }$1"; }
# pv_listed — does `rex ls --json` list the probe session? yes | no | ? (unreadable)
pv_listed() {
    pv_rx_ls
    [[ $PV_RC -eq 0 ]] || { echo "?"; return 0; }
    python3 -c 'import json,sys
try: ss = json.load(sys.stdin).get("sessions") or []
except Exception: print("?"); sys.exit(0)
print("yes" if any(s.get("session_id") == sys.argv[1] for s in ss if isinstance(s, dict)) else "no")' "session:$PV_SID" <<<"$PV_OUT"
}
# pv_rm_tmp — delete the temp directory THIS run created, and nothing else
# (FOLLOWUP-1): PV_TMP_MADE is the exact path `mktemp -d` returned, set once.
# It must be non-empty, absolute, still a real directory, named
# rex-verify.XXXXXX, and its real path must not be /, $HOME, or the current
# directory or one of its ancestors. Any doubt: delete nothing, one warning.
pv_rm_tmp() {
    local d="$PV_TMP_MADE" base real="" cwd="" home="" why=""
    [[ -n "$d" ]] || return 0
    base="${d##*/}"
    if [[ "$d" != /* ]]; then
        why="not an absolute path"
    elif [[ -L "$d" || ! -d "$d" ]]; then
        why="not a directory (any more)"
    elif [[ ! "$base" =~ ^rex-verify\.[A-Za-z0-9]{6}$ ]]; then
        why="its name does not match the rex-verify.XXXXXX template"
    else
        real="$(cd -- "$d" 2>/dev/null && pwd -P)" || real=""
        cwd="$(pwd -P 2>/dev/null)" || cwd=""
        if [[ -n "${HOME:-}" && -d "$HOME" ]]; then home="$(cd -- "$HOME" 2>/dev/null && pwd -P)" || home=""; fi
        if [[ -z "$real" ]]; then
            why="its real path cannot be resolved"
        elif [[ "$real" == / || "$d" == / ]]; then
            why="it is /"
        elif [[ "$real" == "$home" || "$d" == "${HOME:-}" ]]; then
            why="it is \$HOME"
        elif [[ -z "$cwd" ]]; then
            why="the current directory cannot be read"
        elif [[ "$cwd" == "$real" || "$cwd" == "$real"/* ]]; then
            why="it is the current directory or an ancestor of it"
        fi
    fi
    if [[ -n "$why" ]]; then
        echo "warn: rex-verify: not deleting '$d': $why — remove it by hand if it is the probe's temp directory" >&2
        pv_left "the temp directory '$d' remains ($why) — remove it by hand"
        return 0
    fi
    rm -rf -- "$d" 2>/dev/null
    if [[ -e "$d" || -L "$d" ]]; then
        echo "warn: rex-verify: could not delete the temp directory '$d' — remove it by hand" >&2
        pv_left "the temp directory '$d' remains (rm -rf failed) — remove it by hand"
    fi
}
# pv_cleanup — remove the probe session (by id; when `rex new` gave no usable
# id, by its label, but only a session that was NOT in the listing taken
# before `rex new`), the launch record and the temp directory.
# Idempotent; run on every exit path, INT and TERM included.
pv_cleanup() {
    [[ $PV_CLEANED -eq 1 ]] && return 0
    local uuid='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' found=""
    if [[ -z "$PV_SID" && $PV_NEW_TRIED -eq 1 && -n "$PV_LABEL" ]]; then
        if [[ $PV_PRE_OK -ne 1 ]]; then
            pv_left "the session list could not be read before \`rex new\`, so a session labelled '$PV_LABEL' may remain and cannot be told apart from one that was already there — check the Rex app and remove the probe's session there if it exists"
            echo "warn: rex-verify: ${PV_LEFT##*; }" >&2
        else
            pv_rx_ls
            if [[ $PV_RC -eq 0 ]]; then
                found="$(python3 -c 'import json,sys
pre = set(sys.argv[2].split())
ids = [str(s.get("session_id") or "").replace("session:", "") for s in json.load(sys.stdin).get("sessions") or []
       if isinstance(s, dict) and s.get("label") == sys.argv[1]]
new = [i for i in ids if i and i not in pre]
print(new[0] if len(new) == 1 else ("MANY" if new else ""))' "$PV_LABEL" "$PV_PRE_IDS" <<<"$PV_OUT" 2>/dev/null)" || found="UNREADABLE"
            else
                found="UNREADABLE"
            fi
            if [[ "$found" =~ $uuid ]]; then
                PV_SID="$found"
            elif [[ -n "$found" ]]; then
                pv_left "a session labelled '$PV_LABEL' may remain: could not tell which is the probe's ($found) — check the Rex app and remove the probe's session there"
                echo "warn: rex-verify: ${PV_LEFT##*; }" >&2
            fi
        fi
    fi
    # The kill and the listing it needs create no file (FOLLOWUP-2): a full
    # temp filesystem must not keep the session alive.
    if [[ "$PV_SID" =~ $uuid && "$(pv_listed)" != no ]]; then
        pv_rx_kill "$PV_SID"
        if [[ $PV_RC -ne 0 && $PV_RC -ne 3 ]]; then
            echo "warn: could not remove the probe session session:$PV_SID ('$PV_LABEL', exit $PV_RC: $PV_ERR) — remove it in the Rex app" >&2
            pv_left "session:$PV_SID ('$PV_LABEL') may remain: rex kill failed (exit $PV_RC) — remove it in the Rex app"
        fi
    fi
    pv_rm_tmp
    PV_CLEANED=1     # only once every step above was attempted
    return 0
}

# pv_end — clean up, then the one summary line; returns 0 only with no FAIL.
pv_end() {
    pv_cleanup
    trap - EXIT INT TERM
    if [[ $PV_FAILS -eq 0 && -z "$PV_LEFT" ]]; then
        echo "PASS: rex-verify — all ${#REX_VERIFY_OPS[@]} operations behaved as drivers/rex.sh expects (rex ${REX_SV}, API revision ${REX_SA}); probe session removed"
        return 0
    fi
    if [[ $PV_FAILS -eq 0 ]]; then
        echo "FAIL: rex-verify — all ${#REX_VERIFY_OPS[@]} operations passed (rex ${REX_SV}, API revision ${REX_SA}), but cleanup is incomplete: $PV_LEFT"
        return 1
    fi
    echo "FAIL: rex-verify — $PV_FAILS of ${#REX_VERIFY_OPS[@]} operations failed (rex ${REX_SV}, API revision ${REX_SA}); ${PV_LEFT:-probe session removed}"
    return 1
}

# rex_verify — the live contract probe (header: `rex-verify`). Returns 0 when
# every operation passed, 1 on any FAIL, 3 when it cannot probe.
rex_verify() {
    PV_SID="" PV_BID="" PV_PID="" PV_LABEL="" PV_TMP="" PV_TMP_MADE="" PV_DONE="" PV_FAILS=0 PV_CLEANED=0 PV_LEFT=""
    PV_PRE_OK=0 PV_PRE_IDS="" PV_NEW_TRIED=0
    local wait="${FLEET_REX_VERIFY_WAIT:-15}"
    [[ "$wait" =~ ^[0-9]{1,4}$ ]] && (( 10#$wait > 0 )) \
        || { echo "error: rex-verify: FLEET_REX_VERIFY_WAIT must be a whole number of seconds (1-9999), got '$wait'" >&2; return 3; }
    PV_TRIES=$(( 10#$wait * 4 ))
    rex_read
    [[ -n "$REX_B" ]] || { echo "error: rex-verify: no rex CLI found (rex_resolve_bin) — nothing probed" >&2; return 3; }
    [[ $REX_ADDR_OK -eq 1 ]] || { echo "error: rex-verify: FLEET_REX_SERVER='${FLEET_REX_SERVER:-}' is not a local unix:// server — remote Rex hosts are not supported yet (LYS-725 phase 2); nothing probed" >&2; return 3; }
    [[ -n "$REX_SV" ]] || { echo "error: rex-verify: the Rex server (${REX_ADDR:-local Rex server}) is not running or not answering — open Rex; this script never starts it. Nothing probed." >&2; return 3; }
    # FOLLOWUP-2: a relative TMPDIR would give mktemp a relative path that
    # pv_rm_tmp (rightly) refuses to delete. Refuse it before anything exists.
    if [[ "${TMPDIR:-/tmp}" != /* ]]; then
        echo "error: rex-verify: TMPDIR='${TMPDIR}' is not an absolute path — set an absolute TMPDIR (or unset it); nothing probed" >&2
        return 3
    fi
    local where="${REX_ADDR:-local Rex server}" nonce="" label_ok cwd_seen pid_seen recs f ack made="" pre="" c
    local -a srv=(--autostart=false) cands=()
    [[ -n "$REX_ADDR" ]] && srv+=(-S "$REX_ADDR")
    # The label (FOLLOWUP-1): list the sessions BEFORE anything exists, and
    # never take a label that is already there (as spawn refuses its own). The
    # ids listed here are never touched by the label fallback in pv_cleanup.
    # FLEET_REX_VERIFY_NONCES (tests only) gives the candidate nonces in order.
    if pre="$("$REX_B" "${srv[@]}" ls --json 2>/dev/null)" \
        && pre="$(python3 -c 'import json,sys
ss = json.load(sys.stdin).get("sessions")
if not isinstance(ss, list): sys.exit(1)
for s in ss:
    if isinstance(s, dict): print(str(s.get("session_id") or "").replace("session:", ""), s.get("label") or "")' <<<"$pre" 2>/dev/null)"; then
        PV_PRE_OK=1
        PV_PRE_IDS="$(cut -d' ' -f1 <<<"$pre" | tr '\n' ' ')"
    else
        # FOLLOWUP-2: without this listing a lost `rex new` reply could leave
        # the session behind (cleanup cannot tell it apart), so stop here.
        echo "error: rex-verify: cannot read the session list (\`rex ls --json\`) on $where before creating the probe session — nothing created" >&2
        return 3
    fi
    if [[ -n "${FLEET_REX_VERIFY_NONCES:-}" ]]; then
        read -r -a cands <<<"$FLEET_REX_VERIFY_NONCES"
    else
        for c in 1 2 3; do cands+=("$(python3 -c 'import secrets; print(secrets.token_hex(4))' 2>/dev/null)"); done
    fi
    for c in ${cands[@]+"${cands[@]:0:3}"}; do
        [[ "$c" =~ ^[0-9a-f]{8}$ ]] || continue
        if [[ $PV_PRE_OK -eq 1 ]] && grep -qxF -- "fleet-verify/$c" <<<"$(cut -s -d' ' -f2- <<<"$pre")"; then
            continue
        fi
        nonce="$c"; break
    done
    if [[ -z "$nonce" ]]; then
        echo "error: rex-verify: no free fleet-verify/<nonce> label after ${#cands[@]} tries (taken on $where, or no nonce could be made) — nothing created" >&2
        return 3
    fi
    PV_LABEL="fleet-verify/$nonce"
    # The temp directory (FOLLOWUP-1): every step checked; on failure one
    # line, exit 3, no trap, and only a directory this run made is removed.
    made="$(mktemp -d "${TMPDIR:-/tmp}/rex-verify.XXXXXX" 2>/dev/null)" || made=""
    if [[ -z "$made" || ! -d "$made" ]]; then
        echo "error: rex-verify: cannot create a temp directory under '${TMPDIR:-/tmp}' (mktemp -d failed) — nothing probed" >&2
        return 3
    fi
    PV_TMP_MADE="$made"
    PV_TMP="$(cd -- "$made" 2>/dev/null && pwd -P)" || PV_TMP=""
    if [[ -z "$PV_TMP" || ! -d "$PV_TMP" ]] || ! ( umask 077 && mkdir -- "$PV_TMP/state" "$PV_TMP/cwd" ) 2>/dev/null; then
        echo "error: rex-verify: cannot set up the temp directory '$made' — nothing probed" >&2
        PV_TMP=""; pv_rm_tmp
        return 3
    fi
    trap 'pv_cleanup' EXIT
    trap 'pv_cleanup; exit 130' INT
    trap 'pv_cleanup; exit 143' TERM
    echo "rex-verify: rex ${REX_SV} (API revision ${REX_SA:-unknown}) at $where"

    # server.version — the driver's preflight reads rex_version and api_revision.
    if [[ -n "$REX_SV" && "$REX_SA" =~ ^[0-9]+$ ]]; then
        pv_ok server.version "rex_version ${REX_SV}, api_revision ${REX_SA}"
    else
        pv_fail server.version "expected rex_version and a numeric api_revision, saw rex_version '${REX_SV}', api_revision '${REX_SA}'"
    fi
    # api list — every REX_API_METHODS method present (the driver warns on a
    # changed fingerprint and keeps going, so the fingerprint is a note).
    pv_rx api list --json
    local missing=""
    if [[ $PV_RC -eq 0 ]]; then
        missing="$(python3 -c 'import json,sys
d = json.load(sys.stdin); have = set()
for m in d.get("methods") or []: have.add((m.get("invoke") or {}).get("method") or m.get("name"))
for bt in d.get("block_types") or []:
    for m in bt.get("methods") or []: have.add((m.get("invoke") or {}).get("method") or m.get("name"))
print(" ".join(x for x in sys.argv[1].split() if x not in have))' "$REX_API_METHODS" <<<"$PV_OUT" 2>/dev/null)" || missing="<unreadable api list>"
        if [[ -z "$missing" ]]; then
            pv_ok api.list "all $(wc -w <<<"$REX_API_METHODS" | tr -d ' ') methods of REX_API_METHODS present, program_status included"
        else
            pv_fail api.list "expected every method of REX_API_METHODS, missing: $missing"
        fi
        if [[ -n "$REX_FP" && "$REX_FP" != "$REX_API_SHA256" ]]; then
            echo "note: API fingerprint ${REX_FP:0:12}… differs from drivers/rex.env ${REX_API_SHA256:0:12}… — expected before a rex-refresh; the operations below are the check"
        fi
    else
        pv_fail api.list "expected \`rex api list --json\` to answer, saw exit $PV_RC: $PV_ERR"
    fi

    # session.create — `rex new LABEL -c CWD --keep-open --json -- ARGV`, as
    # spawn runs it (duplicated: spawn needs a worktree and an agent). The
    # launch wrapper is the driver's, byte for byte, so FLEET_REX_TTY and
    # FLEET_REX_HOOK reach the script exactly as they reach claude's hooks.
    local hook="$KIT_ROOT/drivers/rex-status.sh"
    # The worker credential block too (LYS-786), with its GH_CONFIG_DIR inside
    # the probe's temp dir so cleanup removes it.
    if ! ( umask 077 && mkdir "$PV_TMP/gh-config" ) 2>/dev/null; then
        pv_fail session.create "could not create the probe's empty GH_CONFIG_DIR $PV_TMP/gh-config"
        pv_skip_rest "no GH_CONFIG_DIR"; pv_end; return 1
    fi
    fleet_worker_cred_env "$PV_TMP/gh-config"
    PV_NEW_TRIED=1
    pv_rx new "$PV_LABEL" -c "$PV_TMP/cwd" --keep-open --json -- \
        /usr/bin/env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u CLAUDE_CODE_SSE_PORT \
        -u CMUX_WORKSPACE_ID -u CMUX_SURFACE_ID -u CMUX_SOCKET_PATH -u T3CODE_THREADS_TOKEN \
        -u FLEET_DRIVER_CALLER -u FLEET_BACKEND -u FLEET_REX_TTY "${FLEET_WORKER_ENV_UNSET[@]}" \
        "FLEET_REX_HOOK=$hook" CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1 "${FLEET_WORKER_ENV_SET[@]}" \
        /bin/sh -c 'FLEET_REX_TTY="$(tty 2>/dev/null)" || FLEET_REX_TTY=; export FLEET_REX_TTY; exec "$@"' \
        fleet-rex-worker /bin/sh -c "$REX_VERIFY_SCRIPT" fleet-verify-probe "$nonce"
    if [[ $PV_RC -ne 0 ]]; then
        pv_fail session.create "expected \`rex new\` to create '$PV_LABEL', saw exit $PV_RC: ${PV_ERR:-$PV_OUT}"
        pv_skip_rest "session.create failed"; pv_end; return 1
    fi
    f="$(python3 -c 'import json,sys
d = json.load(sys.stdin); w = d.get("initial_windows") or [{}]
print(str(d.get("session_id") or "").replace("session:", ""), str(((w[0] or {}).get("block_ids") or [""])[0]).replace("block:", ""))' <<<"$PV_OUT" 2>/dev/null)" || f=""
    PV_SID="${f%% *}" PV_BID="${f#* }"
    local uuid='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    if [[ ! "$PV_SID" =~ $uuid || ! "$PV_BID" =~ $uuid ]]; then
        PV_SID=""
        pv_fail session.create "expected session_id and initial_windows[0].block_ids[0] (full ids), saw: ${PV_OUT:0:300}"
        pv_skip_rest "session.create gave no usable ids"; pv_end; return 1
    fi
    # The launch record spawn would write (duplicated: write_record is
    # spawn-only), in the probe's own 0700 directory, so the driver's kill and
    # prompt provenance checks run for real.
    if ! ( umask 077 && printf 'block=%s\nserver=%s\nlabel=%s\nworktree=%s\ncreated=%s\n' \
        "$PV_BID" "${REX_ADDR:-local}" "$PV_LABEL" "$PV_TMP/cwd" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$PV_TMP/state/$PV_SID" ) 2>/dev/null; then
        pv_fail session.create "session:$PV_SID created, but its launch record $PV_TMP/state/$PV_SID could not be written"
        pv_skip_rest "no launch record"; pv_end; return 1
    fi
    # pid: spawn's confirmation loop reads it from `process` (duplicated).
    local i
    PV_PID=""
    for ((i = 0; i < PV_TRIES; i++)); do
        pv_rx block call -s "session:$PV_SID" -b "block:$PV_BID" process
        if [[ $PV_RC -eq 0 ]]; then
            f="$(python3 -c 'import json,sys
d = json.load(sys.stdin); c = d.get("child") or {}
print("exited" if d.get("last_exit") else (c.get("pid") if isinstance(c.get("pid"), int) else ""))' <<<"$PV_OUT" 2>/dev/null)" || f=""
            [[ "$f" == exited ]] && f=0      # exited before a pid was seen: process.running fails below
            [[ -n "$f" ]] && { PV_PID="$f"; break; }
        fi
        sleep 0.25
    done
    PV_PID="${PV_PID:-0}"
    label_ok=no
    pv_rx ls --json
    [[ $PV_RC -eq 0 ]] && label_ok="$(python3 -c 'import json,sys
ss = json.load(sys.stdin).get("sessions") or []
print(next((s.get("label") for s in ss if isinstance(s, dict) and s.get("session_id") == sys.argv[1]), "<not listed>"))' "session:$PV_SID" <<<"$PV_OUT" 2>/dev/null)" || label_ok="<unreadable>"
    if ! pv_wait_screen "PROBE-READY"; then
        pv_fail session.create "session:$PV_SID created, but the probe script never printed PROBE-READY within ${wait}s (process: ${PV_PID}); screen tail: $(tail -3 <<<"$PV_OUT" | tr '\n' '|')"
        pv_skip_rest "the probe program did not start"; pv_end; return 1
    fi
    cwd_seen="$(sed -n 's/^PROBE-CWD://p' <<<"$PV_OUT" | head -1)"
    pid_seen="$(sed -n 's/^PROBE-PID://p' <<<"$PV_OUT" | head -1)"
    if [[ "$label_ok" == "$PV_LABEL" && "$cwd_seen" == "$PV_TMP/cwd" ]]; then
        pv_ok session.create "session:$PV_SID block:$PV_BID, label '$PV_LABEL' in \`rex ls\`, program cwd $cwd_seen"
    else
        pv_fail session.create "expected label '$PV_LABEL' in \`rex ls --json\` and program cwd '$PV_TMP/cwd', saw label '$label_ok', cwd '${cwd_seen:-<none>}'"
    fi
    # process: running (last_exit null) with the program's own pid — the
    # driver's pid second factor assumes the exec'd argv keeps the pid.
    if [[ "$PV_PID" =~ ^[0-9]+$ && "$PV_PID" != 0 && "$PV_PID" == "$pid_seen" ]]; then
        pv_ok process.running "com.superlogical.terminal.process: running, last_exit null, child.pid $PV_PID = the program's own pid"
    else
        pv_fail process.running "expected com.superlogical.terminal.process to report the running program (last_exit null, child.pid = the program's pid ${pid_seen:-?}), saw child.pid '${PV_PID}'"
    fi
    # output: the driver's `output` (rex capture --trim --unwrap).
    if grep -q "^# rex:${PV_SID}/${PV_BID}/" <<<"$PV_OUT" && grep -qx 'PROBE-READY' <<<"$PV_OUT"; then
        pv_ok format.screen "drivers/rex.sh output shows the screen (header + PROBE-READY)"
    else
        pv_fail format.screen "expected drivers/rex.sh output to print its header and the line PROBE-READY, saw: $(head -1 <<<"$PV_OUT") …"
    fi
    if grep -qx 'PROBE-LINE-0001' <<<"$PV_OUT" && grep -qx 'PROBE-LINE-0300' <<<"$PV_OUT"; then
        pv_ok format.scrollback "drivers/rex.sh output includes scrollback (PROBE-LINE-0001 .. 0300)"
    else
        pv_fail format.scrollback "expected drivers/rex.sh output (FLEET_REX_OUTPUT_LINES=0) to include PROBE-LINE-0001 and PROBE-LINE-0300 (scrolled off screen), saw $(grep -c '^PROBE-LINE-' <<<"$PV_OUT") PROBE-LINE lines"
    fi
    # working: the driver says `working` for no record too, so the raw root
    # record is read as well (duplicated: the driver prints only the word).
    recs=""
    if pv_wait_state working && recs="$(pv_records)" && [[ " $recs " == *" working "* ]]; then
        pv_ok status.working "program_status root record 'working' (OSC 7501 on stdout, the Pi path) -> drivers/rex.sh state: working"
    else
        [[ -n "$recs" ]] || recs="$(pv_records)"
        pv_fail status.working "expected a root 'working' record and state 'working', saw records '$recs', state '$PV_SEEN'"
    fi
    # prompt: a two-line turn through the driver (bracketed-paste check on
    # terminal.modes, block.event paste, send-key Enter).
    pv_ctl prompt "$(pv_handle)" "probe-turn-1 $nonce"$'\n'"probe-turn-2 $nonce"
    if [[ $PV_RC -ne 0 ]]; then
        pv_fail prompt "expected drivers/rex.sh prompt (terminal.modes bracketed_paste, block.event paste, send-key enter) to exit 0, saw exit $PV_RC: $PV_ERR"
        pv_skip_rest "prompt failed"; pv_end; return 1
    fi
    if pv_wait_screen "PROBE-ACK:"; then
        ack="$(grep '^PROBE-ACK:' <<<"$PV_OUT" | head -1)"
        if [[ "$ack" == "PROBE-ACK:bracketed=yes:lines=2:match=yes" ]]; then
            pv_ok prompt "terminal.modes said bracketed_paste on; the two-line turn arrived as ONE bracketed paste, submitted by Enter"
        else
            pv_fail prompt "expected the program to read one bracketed two-line turn (PROBE-ACK:bracketed=yes:lines=2:match=yes), saw $ack"
        fi
    else
        pv_fail prompt "drivers/rex.sh prompt exited 0, but the program never acknowledged the turn within ${wait}s"
        pv_skip_rest "the turn did not arrive"; pv_end; return 1
    fi
    # blocked: reported through drivers/rex-status.sh (claude's hook path).
    if pv_wait_state blocked; then
        pv_ok status.blocked "program_status 'blocked' (kind permission, via drivers/rex-status.sh on FLEET_REX_TTY) -> state: blocked"
    else
        pv_fail status.blocked "expected state 'blocked' after the hook's permission report, saw state '$PV_SEEN', records '$(pv_records)'$(grep -q PROBE-NOHOOK <<<"$PV_OUT" && echo ' (FLEET_REX_HOOK did not reach the program)')"
    fi
    # prompt while blocked: the driver must refuse and send nothing.
    pv_ctl prompt "$(pv_handle)" "probe-refused $nonce"
    if [[ $PV_RC -eq 1 && "$PV_ERR" == *"reports blocked"* ]]; then
        pv_ok prompt.refused "drivers/rex.sh prompt refused while blocked (exit 1, nothing sent)"
    else
        pv_fail prompt.refused "expected drivers/rex.sh prompt to refuse while blocked (exit 1, 'reports blocked'), saw exit $PV_RC: ${PV_ERR:-<no message>}"
    fi
    # send-key: Enter, the driver's own send-key form (duplicated: the driver
    # sends a key only at the end of prompt, which refuses while blocked).
    pv_rx send-key -s "session:$PV_SID" -b "block:$PV_BID" enter
    if [[ $PV_RC -eq 0 ]] && pv_wait_screen "PROBE-KEY:empty=yes"; then
        pv_ok send-key "rex send-key enter reached the program as a bare Enter"
    else
        pv_fail send-key "expected \`rex send-key enter\` to deliver a bare Enter (PROBE-KEY:empty=yes), saw exit $PV_RC ${PV_ERR}; screen: $(grep '^PROBE-' <<<"$PV_OUT" | tail -2 | tr '\n' '|')"
    fi
    # done: reported through the hook's stop mode.
    if pv_wait_state done; then
        pv_ok status.done "program_status root 'done' (drivers/rex-status.sh stop) -> state: done"
    else
        pv_fail status.done "expected state 'done' after the hook's stop report, saw state '$PV_SEEN', records '$(pv_records)'"
    fi
    # write: com.superlogical.terminal.write types the exit line.
    pv_rx block call -s "session:$PV_SID" -b "block:$PV_BID" write "{\"data\":\"probe-exit $nonce\\r\"}"
    if [[ $PV_RC -eq 0 ]] && pv_wait_screen "PROBE-BYE"; then
        pv_ok write "com.superlogical.terminal.write typed a line the program read"
    else
        pv_fail write "expected com.superlogical.terminal.write to type 'probe-exit …' + CR (PROBE-BYE), saw exit $PV_RC ${PV_ERR}; screen: $(grep '^PROBE-' <<<"$PV_OUT" | tail -2 | tr '\n' '|')"
    fi
    # exit: last_exit set on the kept-open block, state dead.
    local exitj=""
    for ((i = 0; i < PV_TRIES; i++)); do
        pv_rx block call -s "session:$PV_SID" -b "block:$PV_BID" process
        [[ $PV_RC -eq 0 ]] && exitj="$(python3 -c 'import json,sys
e = json.load(sys.stdin).get("last_exit"); print(json.dumps(e, separators=(",", ":")) if e else "")' <<<"$PV_OUT" 2>/dev/null)" || exitj=""
        [[ -n "$exitj" ]] && break
        sleep 0.25
    done
    if [[ -n "$exitj" ]] && pv_wait_state dead; then
        pv_ok process.exit "com.superlogical.terminal.process last_exit $exitj on the kept-open block -> state: dead"
    else
        pv_fail process.exit "expected last_exit set after the program exited (42) and state 'dead', saw last_exit '${exitj:-null}', state '$PV_SEEN'"
    fi
    pv_ctl output "$(pv_handle)"
    if [[ $PV_RC -eq 0 ]] && grep -q '^# program exited: ' <<<"$PV_OUT" && grep -qx 'PROBE-BYE' <<<"$PV_OUT"; then
        pv_ok format.after-exit "drivers/rex.sh output still reads the kept-open block and says the program exited"
    else
        pv_fail format.after-exit "expected drivers/rex.sh output to read the exited block ('# program exited:' + PROBE-BYE), saw exit $PV_RC ${PV_ERR}"
    fi
    # kill: the driver closes the worker's block, then removes the emptied session.
    pv_ctl kill "$(pv_handle)"
    if [[ $PV_RC -eq 0 && ! -e "$PV_TMP/state/$PV_SID" ]]; then
        pv_ok kill "drivers/rex.sh kill closed block:$PV_BID (launch record + pid proof) and removed the launch record"
    else
        pv_fail kill "expected drivers/rex.sh kill to exit 0 and remove the launch record, saw exit $PV_RC (${PV_ERR:-no message}), record $([[ -e "$PV_TMP/state/$PV_SID" ]] && echo present || echo removed)"
    fi
    f="$(pv_listed)"
    if [[ "$f" == no ]]; then
        pv_ok session.destroy "session:$PV_SID is gone from \`rex ls\` (emptied session removed)"
    else
        pv_fail session.destroy "expected session:$PV_SID removed after kill, saw it listed: $f"
    fi
    pv_ctl state "$(pv_handle)"
    if [[ $PV_RC -eq 0 && "$PV_OUT" == dead ]]; then
        pv_ok state.after-kill "drivers/rex.sh state: dead for the removed session"
    else
        pv_fail state.after-kill "expected state 'dead' after kill, saw '${PV_OUT}' (exit $PV_RC ${PV_ERR})"
    fi
    pv_end
}

set_rex_record() {   # set_rex_record VERSION API SHA — rewrite drivers/rex.env.
    local tmp
    tmp="$(mktemp "${REX_ENV_FILE}.XXXXXX")"
    sed -e "s/^REX_VERIFIED_VERSION=.*/REX_VERIFIED_VERSION=$1/" \
        -e "s/^REX_VERIFIED_API_REVISION=.*/REX_VERIFIED_API_REVISION=$2/" \
        -e "s/^REX_API_SHA256=.*/REX_API_SHA256=$3/" "$REX_ENV_FILE" > "$tmp"
    if ! grep -qx "REX_VERIFIED_VERSION=$1" "$tmp" || ! grep -qx "REX_VERIFIED_API_REVISION=$2" "$tmp" \
        || ! grep -qx "REX_API_SHA256=$3" "$tmp"; then
        rm -f "$tmp"; echo "error: could not rewrite the record in $REX_ENV_FILE" >&2; exit 1
    fi
    mv "$tmp" "$REX_ENV_FILE"
}

# cmd_rex_refresh — re-take the fingerprint (and the "last verified with"
# build) from the running local server after a real API change. No version
# argument (LYS-727): the beta updates itself, so whatever build the server
# runs is what gets recorded.
cmd_rex_refresh() {
    local restored=0
    local old_v="$REX_VERIFIED_VERSION" old_a="$REX_VERIFIED_API_REVISION" old_s="$REX_API_SHA256" vrc=0
    # The live probe first (LYS-788): the record changes only after every
    # operation the driver performs behaved as it expects. There is no flag
    # to skip it — a refresh without a live check is how the record went
    # seven builds stale in meaning.
    echo "probe: bin/t3-bump.sh rex-verify" >&2
    rex_verify >&2 || vrc=$?
    if [[ $vrc -ne 0 ]]; then
        echo "error: rex-verify did not pass (exit $vrc; lines above) — drivers/rex.env unchanged. Fix drivers/rex.sh (or the Rex server) until bin/t3-bump.sh rex-verify passes, then refresh again." >&2
        exit 1
    fi
    rex_read
    [[ -n "$REX_B" ]] || { echo "error: no rex CLI found (rex_resolve_bin) — drivers/rex.env unchanged" >&2; exit 1; }
    [[ $REX_ADDR_OK -eq 1 ]] \
        || { echo "error: FLEET_REX_SERVER='${FLEET_REX_SERVER:-}' is not a local unix:// server — drivers/rex.env unchanged" >&2; exit 1; }
    [[ -n "$REX_SV" ]] \
        || { echo "error: the Rex server (${REX_ADDR:-local}) is not reachable — open Rex; the fingerprint is taken from it. drivers/rex.env unchanged." >&2; exit 1; }
    [[ "$REX_SV" =~ ^[0-9A-Za-z][0-9A-Za-z.+-]*$ && "$REX_SA" =~ ^[0-9]+$ && "$REX_FP" =~ ^[0-9a-f]{64}$ ]] \
        || { echo "error: could not read the server version ('$REX_SV') / API revision ('$REX_SA') / API list fingerprint ('$REX_FP') — drivers/rex.env unchanged" >&2; exit 1; }
    [[ "$REX_HS" != no ]] || echo "warn: the server has no program_status method — fleet state will read only working/dead" >&2
    if [[ -n "$REX_CV" ]] && [[ "$(rex_vcmp "$REX_SV" "$REX_CV" 2>/dev/null)" == "-1" ]]; then
        echo "note: the server runs rex ${REX_SV}, older than the CLI rex ${REX_CV}; the record is taken from the server (restart Rex and refresh again to record the newer build)" >&2
    fi
    restore_rex() {
        [[ $restored == 1 ]] && return 0
        restored=1
        set_rex_record "$old_v" "$old_a" "$old_s"
        echo "restored: drivers/rex.env (sha ${old_s:0:12}…, last verified with rex ${old_v}, API revision ${old_a})" >&2
    }
    trap 'restore_rex; exit 130' INT TERM
    echo "record: sha ${old_s:0:12}… (rex ${old_v}, API ${old_a}) -> sha ${REX_FP:0:12}… (rex ${REX_SV}, API ${REX_SA}) (drivers/rex.env)" >&2
    set_rex_record "$REX_SV" "$REX_SA" "$REX_FP"
    echo "self-test: $SELFTEST" >&2
    if ! "$SELFTEST" >&2; then
        echo "RED: the self-test failed with the new record. Compare \`rex api describe\` of the methods in REX_API_METHODS (drivers/_contract.sh) between the builds, port drivers/rex.sh, then retry." >&2
        restore_rex
        trap - INT TERM
        exit 1
    fi
    trap - INT TERM
    cat <<EOF
GREEN: drivers/rex.env now records API sha ${REX_FP:0:12}…, last verified with rex ${REX_SV} (API revision ${REX_SA}) — uncommitted.
The live probe (rex-verify) passed against ${REX_ADDR:-the local Rex server}: session create, process facts,
working / blocked / done reports, screen + scrollback, prompt, key, write, exit, kill and session removal.
It does not launch claude, codex or pi themselves (see the rex-verify header). Remaining:
  1. If drivers/rex.sh changed, update the "State mapping (rex …)" header there to the build recorded above.
  2. Commit on a feature branch (e.g. fix(fleet): refresh the rex API record) and open a PR — never on main.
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
    rex-verify)  [[ $# -eq 1 ]] || usage; rc=0; rex_verify || rc=$?; exit "$rc" ;;
    rex-refresh) [[ $# -eq 1 ]] || usage; cmd_rex_refresh ;;
    *)        usage ;;
esac
