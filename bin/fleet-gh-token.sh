#!/bin/bash
# Tracing off FIRST, before any line can expand the key or the JWT (same guard
# as bin/pi-worker.sh): an inherited SHELLOPTS=xtrace, `bash -x`, or a DEBUG
# trap left by BASH_ENV would otherwise print them.
set +x
trap - DEBUG ERR RETURN EXIT
set +xv
#
# fleet-gh-token.sh — print a one-hour installation token for the fleet's
# GitHub App on stdout (LYS-786, layer 5). For the ORCHESTRATOR's push and
# draft-PR step only; never for a worker.
#
# STATUS: built and stub-tested, NOT LIVE. The App does not exist yet (Zach
# creates it, LYS-796) and the dispatch skill's push step does not use this
# script yet. Wiring it in is the next step, after a live check.
#
# Usage: fleet-gh-token.sh            # prints the token, nothing else
#   e.g. GH_TOKEN="$(bin/fleet-gh-token.sh)" gh pr create --draft ...
#
# Inputs:
#   - private key: macOS keychain item `fleet-github-app-key` (the App's PEM
#     private key), read INSIDE this script by command substitution. `security`
#     prints a multi-line secret as hex; both forms are accepted.
#     Store it once with (the key is in that one command's arguments while it
#     runs; do it in your own terminal, not from an agent):
#       security add-generic-password -U -a "$USER" -s fleet-github-app-key -w "$(cat app.private-key.pem)"
#   - App ID and installation ID: bin/fleet-gh-token.conf (not secret), lines
#     `app_id=<digits>` and `installation_id=<digits>`;
#     FLEET_GH_TOKEN_CONFIG names another file.
#
# The key goes to exactly one place: the stdin of `openssl dgst -sign
# /dev/stdin`. It is never an argument of any process, never in any child's
# environment, never written to a file, never printed. The signed JWT (10
# minutes) reaches curl on its stdin as a header (`-H @-`), never in argv.
# Output: the token on stdout and nothing else; any refusal is one line on
# stderr, exit 1 (exit 2 for a usage error).

set -euo pipefail

# System tools by absolute path. Literal constants: nothing in the environment
# or the arguments moves them. bin/fleet-selftest.sh runs a COPY of this script
# with this one line rewritten to its fake tools (the seam, as in pi-worker.sh).
TOOL_USR=/usr/bin
SECURITY="$TOOL_USR/security" OPENSSL="$TOOL_USR/openssl" CURL="$TOOL_USR/curl" PYTHON3="$TOOL_USR/python3"

KEY_ITEM="fleet-github-app-key"
API="https://api.github.com"
SELF="${BASH_SOURCE[0]}"
[[ "$SELF" == */* ]] || SELF="./$SELF"
KIT_ROOT="$(cd "${SELF%/*}/.." && pwd -P)"
CONF="${FLEET_GH_TOKEN_CONFIG:-$KIT_ROOT/bin/fleet-gh-token.conf}"

refuse() { echo "fleet-gh-token: $*" >&2; exit 1; }

case "${1:-}" in
    "") ;;
    -h|--help) sed -n '9,36p' "$SELF" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "fleet-gh-token: takes no arguments (usage: fleet-gh-token.sh)" >&2; exit 2 ;;
esac

# ── config: one read of the file, every field validated before the keychain ──
[[ -f "$CONF" && ! -L "$CONF" ]] || refuse "config file $CONF is missing (needs app_id=<digits> and installation_id=<digits>)"
CONF_TEXT="$(cat -- "$CONF" 2>/dev/null)" || refuse "config file $CONF cannot be read"
conf_field() {   # conf_field NAME — the last NAME=value line's value, digits only
    local v
    v="$(printf '%s\n' "$CONF_TEXT" | sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\\([^[:space:]#]*\\).*$/\\1/p" | tail -1)"
    [[ -n "$v" ]] || return 1
    [[ "$v" =~ ^[1-9][0-9]{0,18}$ ]] || return 2
    printf '%s' "$v"
}
rc=0; APP_ID="$(conf_field app_id)" || rc=$?
[[ $rc -eq 0 ]] || { [[ $rc -eq 1 ]] && refuse "field app_id is missing or empty in $CONF"; refuse "field app_id in $CONF is not a number"; }
rc=0; INSTALLATION_ID="$(conf_field installation_id)" || rc=$?
[[ $rc -eq 0 ]] || { [[ $rc -eq 1 ]] && refuse "field installation_id is missing or empty in $CONF"; refuse "field installation_id in $CONF is not a number"; }

for t in "$SECURITY" "$OPENSSL" "$CURL" "$PYTHON3"; do
    [[ -x "$t" ]] || refuse "required tool $t not found"
done

# ── the key: command substitution (a pipe into this shell), never argv ──
KEY="$("$SECURITY" find-generic-password -s "$KEY_ITEM" -w 2>/dev/null)" || KEY=""
[[ -n "$KEY" ]] || refuse "keychain item $KEY_ITEM is missing or empty (see the header of $SELF for how to store the App's private key)"
if [[ "$KEY" != *"-----BEGIN"* ]]; then
    # `security -w` prints a secret that contains a newline as hex. Decode with
    # builtins only, so the key reaches no other process.
    [[ "$KEY" =~ ^[0-9A-Fa-f]+$ && $(( ${#KEY} % 2 )) -eq 0 ]] || { KEY=""; refuse "keychain item $KEY_ITEM does not hold a PEM private key"; }
    esc="" i=0
    while (( i < ${#KEY} )); do esc+="\\x${KEY:i:2}"; i=$(( i + 2 )); done
    printf -v KEY '%b' "$esc"
    esc=""
fi
[[ "$KEY" == *"-----BEGIN"*"PRIVATE KEY-----"* ]] || { KEY=""; refuse "keychain item $KEY_ITEM does not hold a PEM private key"; }

# ── JWT (RS256): iat 60 s back for clock skew, exp 9 minutes ahead ──
b64url() { "$PYTHON3" -c 'import base64,sys; sys.stdout.write(base64.urlsafe_b64encode(sys.stdin.buffer.read()).decode().rstrip("="))'; }
NOW="$(/bin/date +%s)"
[[ "$NOW" =~ ^[0-9]+$ ]] || { KEY=""; refuse "cannot read the clock"; }
HEADER="$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | b64url)" || { KEY=""; refuse "cannot encode the JWT header"; }
PAYLOAD="$(printf '{"iat":%s,"exp":%s,"iss":"%s"}' "$(( NOW - 60 ))" "$(( NOW + 540 ))" "$APP_ID" | b64url)" \
    || { KEY=""; refuse "cannot encode the JWT payload"; }
SIGNING_INPUT="$HEADER.$PAYLOAD"
# printf is a builtin: the key goes from this shell straight into openssl's stdin.
SIG="$(printf '%s\n' "$KEY" | "$OPENSSL" dgst -sha256 -sign /dev/stdin <(printf '%s' "$SIGNING_INPUT") 2>/dev/null | b64url)" || SIG=""
KEY=""
[[ -n "$SIG" ]] || refuse "openssl could not sign the JWT with keychain item $KEY_ITEM (not an RSA private key?)"
JWT="$SIGNING_INPUT.$SIG"

# ── installation token: the JWT as a header on curl's stdin ──
RESP="$(printf 'Authorization: Bearer %s\nAccept: application/vnd.github+json\nX-GitHub-Api-Version: 2022-11-28\n' "$JWT" \
    | "$CURL" -sS --max-time 30 -X POST -H @- "$API/app/installations/$INSTALLATION_ID/access_tokens" 2>/dev/null)" || {
    JWT=""; refuse "the GitHub API call failed (POST /app/installations/$INSTALLATION_ID/access_tokens; network or curl error)"
}
JWT=""
TOKEN="$(printf '%s' "$RESP" | "$PYTHON3" -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.stderr.write("the GitHub API answered with something that is not JSON\n"); sys.exit(1)
t = d.get("token") if isinstance(d, dict) else None
if not isinstance(t, str) or not t:
    m = d.get("message") if isinstance(d, dict) else None
    sys.stderr.write("the GitHub API returned no token%s\n" % ((": " + str(m)[:200]) if m else "")); sys.exit(1)
print(t)
' 2>&1)" || { RESP=""; refuse "${TOKEN:-the GitHub API returned no token}"; }
RESP=""
[[ "$TOKEN" =~ ^[A-Za-z0-9_]+$ ]] || refuse "the GitHub API returned a token with unexpected characters"
printf '%s\n' "$TOKEN"
