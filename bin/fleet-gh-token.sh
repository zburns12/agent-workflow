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
# STATUS: live since LYS-796 (2026-12-10). The App is `lysten-fleet` in org
# `lystening` (IDs in bin/fleet-gh-token.conf), installed on the `lystening/*`
# repositories only — NOT on the kit repo. bin/fleet-push.sh uses this script
# (both modes) for the orchestrator's push and draft pull request there.
#
# Usage: fleet-gh-token.sh            # prints the token, nothing else
#        fleet-gh-token.sh --git-credential <get|store|erase>
#   Only `security` gets a real HOME: this user's, from the user database,
#   not the caller's, in both forms. Every other child (python, openssl,
#   curl, sed) gets the empty /var/empty, and python runs isolated (-I), so
#   no startup file from a home directory can read the key or the token.
#   The second form is a git credential helper (bin/fleet-push.sh passes it
#   for one push with `-c credential.helper= -c credential.helper=<abs path>
#   --git-credential`). For `get` it reads git's request on stdin and answers
#   `username=x-access-token` / `password=<token>` ONLY when the request names
#   protocol https and host github.com (no port, no `url=`, no NUL or CR, no
#   repeated field, a `path` if any under `lystening/`); for anything else,
#   and for `store`, `erase` or an unknown operation, it prints nothing and
#   exits 0. The token goes only to git over that pipe.
#
# Inputs:
#   - private key: macOS keychain item `fleet-github-app-key` (the App's PEM
#     private key), read INSIDE this script by command substitution. `security`
#     prints a multi-line secret as hex; both forms (PEM text, or the PEM as
#     one line of hex) are accepted. Store it once, in your own terminal, never
#     through an agent, in ONE of these ways:
#       a. security add-generic-password -U -a "$USER" -s fleet-github-app-key -w "$(cat app.private-key.pem)"
#          WARNING: the key is in that command's ARGUMENTS while it runs
#          (visible to `ps` for any process of this user for that moment).
#       b. security add-generic-password -U -a "$USER" -s fleet-github-app-key -w
#          and paste the single-line hex form at the prompt
#          (xxd -p app.private-key.pem | tr -d '\n' | pbcopy). Caution: a
#          terminal line takes at most 1024 bytes and a 2048-bit key is ~3.4k
#          hex characters, so the paste may be cut; check with this script,
#          which refuses a cut key with one line.
#       c. Keychain Access > New Password Item (name fleet-github-app-key,
#          account = your user), paste the hex form. The first read by
#          `security` then asks for permission; choose Always Allow.
#   - App ID and installation ID: bin/fleet-gh-token.conf (not secret), lines
#     `app_id=<digits>` and `installation_id=<digits>`;
#     FLEET_GH_TOKEN_CONFIG names another file.
#
# The key goes to exactly one place: the stdin of `openssl dgst -sign
# /dev/stdin`. It is never an argument of any process, never in any child's
# environment, never written to a file, never printed. The signed JWT (10
# minutes) reaches curl on its stdin as a header (`-H @-`), never in argv.
# Output: the token on stdout and nothing else (an installation token is
# `ghs_` + letters, digits, `_`, `.` and `-`; any other character is refused);
# any refusal is one line on stderr, exit 1 (exit 2 for a usage error).

# Every variable this script assigns is unset here, before first use: an
# inherited export of the same name (KEY, JWT, …) would otherwise keep its
# export attribute, and the key or the JWT would reach every child's
# environment (FOLLOWUP-1 #4). A read-only one cannot be cleared: refuse.
unset -v KEY JWT TOKEN RESP SIG SIGNING_INPUT HEADER PAYLOAD NOW APP_ID INSTALLATION_ID \
    CONF CONF_TEXT SELF KIT_ROOT KEY_ITEM API TOOL_USR SECURITY OPENSSL CURL PYTHON3 RUN PEM esc i t rc \
    MODE CRED_OK USER_HOME EMPTY_HOME SECRUN 2>/dev/null \
    || { echo "fleet-gh-token: a variable this script uses is read-only in the calling environment; refusing" >&2; exit 1; }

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
# RUN — every child process runs with an explicit minimal environment, never
# this shell's exports (second layer behind the unset above).
# The keychain needs the real HOME; it comes from the user database, never
# from the caller: git hands this helper whatever HOME it was given
# (bin/fleet-push.sh runs git with an empty, unwritable HOME so ~/.netrc is
# never read). The lookup goes through the TOOL_USR seam. Only `security`
# gets it (SECRUN); every other child gets EMPTY_HOME (RUN).
USER_HOME="$(/usr/bin/env -i "PATH=/usr/bin:/bin" "$PYTHON3" -I -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null)" || USER_HOME=""
[[ "$USER_HOME" == /* && "$USER_HOME" != *$'\n'* && -d "$USER_HOME" ]] || refuse "cannot resolve this user's home directory from the user database"
EMPTY_HOME=/var/empty
[[ -d "$EMPTY_HOME" && ! -L "$EMPTY_HOME" && ! -w "$EMPTY_HOME" ]] || refuse "$EMPTY_HOME is not an existing, unwritable directory"
RUN=(/usr/bin/env -i "PATH=/usr/bin:/bin" "HOME=$EMPTY_HOME")
SECRUN=(/usr/bin/env -i "PATH=/usr/bin:/bin" "HOME=$USER_HOME")

MODE=token
case "${1:-}" in
    "") [[ $# -eq 0 ]] || { echo "fleet-gh-token: takes no arguments" >&2; exit 2; } ;;
    -h|--help) "${RUN[@]}" sed -n '/^# fleet-gh-token.sh —/,/^# any refusal is one line/p' "$SELF" | "${RUN[@]}" sed 's/^# \{0,1\}//'; exit 0 ;;
    --git-credential)
        # git's helper protocol: store / erase / unknown operations get nothing.
        # stdin is drained so git never sees a broken pipe.
        if [[ $# -ne 2 || "$2" != get ]]; then "${RUN[@]}" cat >/dev/null 2>&1 || true; exit 0; fi
        MODE=credential ;;
    *) echo "fleet-gh-token: unknown argument (usage: fleet-gh-token.sh [--git-credential <operation>])" >&2; exit 2 ;;
esac

if [[ "$MODE" == credential ]]; then
    # The request is parsed by python from raw bytes: a NUL, a CR, a `url=`
    # line, a repeated protocol/host/path/username, a port, or any host but
    # github.com over https means "not ours" — print nothing, exit 0. Only
    # the lines before the first blank line are the request (git's protocol).
    CRED_OK="$("${RUN[@]}" "$PYTHON3" -I -c '
import re, sys
data = sys.stdin.buffer.read(65537)
if len(data) > 65536 or b"\0" in data or b"\r" in data:
    sys.exit(0)
try:
    text = data.decode("utf-8")
except UnicodeDecodeError:
    sys.exit(0)
seen = {}
for line in text.split("\n"):
    if line == "":
        break
    k, sep, v = line.partition("=")
    if not sep:
        sys.exit(0)
    if k == "url":
        sys.exit(0)
    if k in ("protocol", "host", "path", "username", "password"):
        if k in seen:
            sys.exit(0)
        seen[k] = v
if seen.get("protocol") != "https" or seen.get("host") != "github.com":
    sys.exit(0)
if "password" in seen or seen.get("username", "x-access-token") != "x-access-token":
    sys.exit(0)
if "path" in seen and not re.fullmatch(r"lystening/[A-Za-z0-9._-]{1,100}", seen["path"]):
    sys.exit(0)
print("ok")
' 2>/dev/null)" || CRED_OK=""
    [[ "$CRED_OK" == ok ]] || exit 0
fi

# ── config: one read of the file, every field validated before the keychain ──
[[ -f "$CONF" && ! -L "$CONF" ]] || refuse "config file $CONF is missing (needs app_id=<digits> and installation_id=<digits>)"
CONF_TEXT="$("${RUN[@]}" cat -- "$CONF" 2>/dev/null)" || refuse "config file $CONF cannot be read"
conf_field() {   # conf_field NAME — the last NAME=value line's value, digits only
    local v
    v="$(printf '%s\n' "$CONF_TEXT" | "${RUN[@]}" sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\\([^[:space:]#]*\\).*$/\\1/p" | "${RUN[@]}" tail -1)"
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
KEY="$("${SECRUN[@]}" "$SECURITY" find-generic-password -s "$KEY_ITEM" -w 2>/dev/null)" || KEY=""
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
[[ "$KEY" == *"-----BEGIN"*"PRIVATE KEY-----"*"-----END"*"PRIVATE KEY-----"* ]] || { KEY=""; refuse "keychain item $KEY_ITEM does not hold a PEM private key"; }

# ── JWT (RS256): iat 60 s back for clock skew, exp 9 minutes ahead ──
b64url() { "${RUN[@]}" "$PYTHON3" -I -c 'import base64,sys; sys.stdout.write(base64.urlsafe_b64encode(sys.stdin.buffer.read()).decode().rstrip("="))'; }
NOW="$("${RUN[@]}" /bin/date +%s)"
[[ "$NOW" =~ ^[0-9]+$ ]] || { KEY=""; refuse "cannot read the clock"; }
HEADER="$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | b64url)" || { KEY=""; refuse "cannot encode the JWT header"; }
PAYLOAD="$(printf '{"iat":%s,"exp":%s,"iss":"%s"}' "$(( NOW - 60 ))" "$(( NOW + 540 ))" "$APP_ID" | b64url)" \
    || { KEY=""; refuse "cannot encode the JWT payload"; }
SIGNING_INPUT="$HEADER.$PAYLOAD"
# printf is a builtin: the key goes from this shell straight into openssl's stdin.
SIG="$(printf '%s\n' "$KEY" | "${RUN[@]}" "$OPENSSL" dgst -sha256 -sign /dev/stdin <(printf '%s' "$SIGNING_INPUT") 2>/dev/null | b64url)" || SIG=""
KEY=""
[[ -n "$SIG" ]] || refuse "openssl could not sign the JWT with keychain item $KEY_ITEM (not an RSA private key?)"
JWT="$SIGNING_INPUT.$SIG"

# ── installation token: the JWT as a header on curl's stdin ──
RESP="$(printf 'Authorization: Bearer %s\nAccept: application/vnd.github+json\nX-GitHub-Api-Version: 2022-11-28\n' "$JWT" \
    | "${RUN[@]}" "$CURL" -q -sS --max-time 30 -X POST -H @- "$API/app/installations/$INSTALLATION_ID/access_tokens" 2>/dev/null)" || {
    JWT=""; refuse "the GitHub API call failed (POST /app/installations/$INSTALLATION_ID/access_tokens; network or curl error)"
}
JWT=""
TOKEN="$(printf '%s' "$RESP" | "${RUN[@]}" "$PYTHON3" -I -c '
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
[[ "$TOKEN" =~ ^[A-Za-z0-9_.-]+$ ]] || { TOKEN=""; refuse "the GitHub API returned a token with unexpected characters"; }
if [[ "$MODE" == credential ]]; then
    printf 'username=x-access-token\npassword=%s\n' "$TOKEN"
else
    printf '%s\n' "$TOKEN"
fi
TOKEN=""
