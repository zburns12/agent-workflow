#!/usr/bin/env bash
#
# t3-bump.sh — keep the T3 pin (t3/t3.env T3_VERSION) in step with the T3 Code
# servers the fleet dispatches to. The desktop app auto-updates, so the pin
# drifts; drivers/t3code.sh only WARNS on drift at spawn — this is the hard
# signal. Cadence: run `check` weekly (README, computers.md); it is not
# scheduled anywhere.
#
# Usage:
#   t3-bump.sh check
#       Prints the pin, the local server's running version, npm `latest`, and
#       each remote host's running version (hosts from computers.md `SSH:`
#       lines; a host whose ssh is not non-interactive-ready is skipped
#       quietly). Exit 0 when pin == local server; 1 on drift (one line says
#       which way); 3 when the local version cannot be read.
#   t3-bump.sh to <version>
#       Rewrites T3_VERSION in t3/t3.env, runs bin/t3-smoke.sh against a
#       scratch server of that version, and on green prints the remaining
#       manual steps. On red (or interrupt) it restores the old pin. It never
#       commits, pushes, mints a token, or restarts anything.
#
# Env (tests / unusual setups):
#   T3_BUMP_LOCAL_URL  local server base URL (default http://127.0.0.1:$T3_PORT)
#   T3_BUMP_HOSTS_FILE host list (default computers.md at the repo root)
#   T3_BUMP_SMOKE      smoke command for `to` (default bin/t3-smoke.sh)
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

usage() { echo "usage: t3-bump.sh check | t3-bump.sh to <version>" >&2; exit 2; }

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

cmd_check() {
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
    check) [[ $# -eq 1 ]] || usage; cmd_check ;;
    to)    [[ $# -eq 2 ]] || usage; cmd_to "$2" ;;
    *)     usage ;;
esac
