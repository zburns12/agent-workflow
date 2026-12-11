#!/bin/bash
# Tracing off FIRST (same guard as bin/fleet-gh-token.sh): an inherited
# SHELLOPTS=xtrace, `bash -x`, or a DEBUG trap left by BASH_ENV would otherwise
# print the client secret or the token.
set +x
trap - DEBUG ERR RETURN EXIT INT TERM HUP
set +xv
#
# fleet-linear.sh — Linear writes AS THE ENGINEERING AGENT (Linear OAuth app
# "Lysten Engineering Agent", LYS-796), for the orchestrator (Claude Code or
# Pi). Never for a worker.
#
# Usage:
#   fleet-linear.sh whoami
#       one line: the identity's name and whether it is an app actor.
#   fleet-linear.sh comment <LYS-n> --harness <claude|pi> --body-file <file>
#       posts a comment whose first line is `Engineering agent (<harness>
#       orchestrator):`, then the file; prints the comment's URL.
#   fleet-linear.sh state <LYS-n> <In Progress|In Review|Merged>
#       moves the issue to that state of its own team. Done, Canceled,
#       Backlog, Todo and Duplicate are human decisions (Done = delivered,
#       Todo = the execution approval) and are refused, as is any other name.
#
# Every invocation gets exactly ONE fresh token by the client-credentials
# flow, reuses it for every request of that invocation (lookups and the
# write), and revokes it on every exit path after the mint (success, refusal,
# API error). A failed mint (rate-limited, rejected client or scope, not
# JSON, no token) or an authentication error after the mint is one line and
# a non-zero exit: never retried. One exception (live finding, FOLLOWUP-1):
# Linear can hand out a token that is dead on arrival when it is minted just
# after another token was revoked. If the FIRST request of an invocation (a
# read) gets HTTP 401 or a GraphQL AUTHENTICATION_ERROR / UNAUTHENTICATED,
# that token never worked: one quiet revoke attempt, then ONE replacement is
# minted after the settle time and the first request repeated. Never after a
# write was attempted, never twice. 403 / FORBIDDEN (a valid token that may
# not do this) is final: one line, exit 1, the token revoked as usual.
# Spacing: every revoke touches ${FLEET_LINEAR_LOG's directory}/last-revoke
# (empty, 0600; its mtime is the only content), and a mint waits until that
# stamp is ${FLEET_LINEAR_REVOKE_SETTLE:-3} seconds old (0 to 30), so
# back-to-back commands are spaced automatically. Signals (INT, TERM, HUP)
# are held from the mint request until the token is assigned, and the mint's
# and the revoke's curl ignore them (a process-group signal cannot end them
# early), so a signal in that window still ends in the revoke. Nothing is cached, written or exported: there is nothing long-lived
# to renew. A failed revoke is one line on stderr and does not change the
# exit status (the token then expires on its own after 30 days).
#
# Inputs:
#   - client secret: keychain item `fleet-linear-engineering`, read INSIDE this
#     script by command substitution; it reaches only curl's stdin
#     (`--data-urlencode client_secret@-`). Never an argument, never in a
#     child's environment, never a file, never printed.
#   - client ID and scopes: bin/fleet-linear.conf (not secret), lines
#     `client_id=<32 hex>` and `scopes=read,issues:create,comments:create`,
#     validated before the keychain is read. The scope list is FIXED: asking
#     for a different set replaces the app's credentials workspace-wide.
#     FLEET_LINEAR_CONFIG names another file.
#   - the token reaches curl only as a header on its stdin; GraphQL requests
#     are JSON built by python with variables (nothing from the arguments or
#     the body file is spliced into a query).
# Log: every comment / state run that passed argument checks appends one line
# (time, command, issue, harness, result; never the body, never a credential)
# to ${FLEET_LINEAR_LOG:-~/.local/state/fleet-linear/writes.log} (0700 dir,
# 0600 file).
# Output: fixed-format lines; a refusal or API error is one line on stderr,
# exit 1 (exit 2 for a usage error).

# Every variable this script assigns is unset here, before first use (an
# inherited export of the same name keeps its export attribute).
unset -v SECRET TOKEN RESP REQ CMD ISSUE HARNESS BODY_FILE TARGET CONF CONF_TEXT CLIENT_ID SCOPES SELF KIT_ROOT \
    ITEM SCOPES_FIXED TOOL_USR SECURITY CURL PYTHON3 RUN LOG LOGDIR WRITE RESULT OUT ISSUE_UUID STATE_ID rc v code t \
    SETTLE STAMP SIG_GOT FIRST_GQL FIRST_ANS DOA_CODE EMPTY_HOME SECRUN \
    2>/dev/null \
    || { echo "fleet-linear: a variable this script uses is read-only in the calling environment; refusing" >&2; exit 1; }

set -euo pipefail

# System tools by absolute path; bin/fleet-selftest.sh rewrites this one line
# to its fake tools (the seam, as in bin/fleet-gh-token.sh).
TOOL_USR=/usr/bin
SECURITY="$TOOL_USR/security" CURL="$TOOL_USR/curl" PYTHON3="$TOOL_USR/python3"

ITEM="fleet-linear-engineering"
SCOPES_FIXED="read,issues:create,comments:create"
SELF="${BASH_SOURCE[0]}"
[[ "$SELF" == */* ]] || SELF="./$SELF"
KIT_ROOT="$(cd "${SELF%/*}/.." && pwd -P)"
CONF="${FLEET_LINEAR_CONFIG:-$KIT_ROOT/bin/fleet-linear.conf}"
LOG="${FLEET_LINEAR_LOG:-${HOME:-/nonexistent}/.local/state/fleet-linear/writes.log}"
# Only `security` gets the caller's HOME (SECRUN, the keychain needs it);
# every other child (python, curl, touch, sleep) gets the empty /var/empty
# (RUN), and python runs isolated (-I): no startup file from a home
# directory can read the secret or the token.
EMPTY_HOME=/var/empty
RUN=(/usr/bin/env -i "PATH=/usr/bin:/bin" "HOME=$EMPTY_HOME")
SECRUN=(/usr/bin/env -i "PATH=/usr/bin:/bin" "HOME=${HOME:-/}")
TOKEN="" WRITE="" RESULT="" SIG_GOT=""

refuse() { echo "fleet-linear: $*" >&2; exit 1; }
usage() {
    echo "fleet-linear: $*" >&2
    echo "usage: fleet-linear.sh whoami | comment <LYS-n> --harness <claude|pi> --body-file <file> | state <LYS-n> <In Progress|In Review|Merged>" >&2
    exit 2
}

# ── arguments: every check before the config, the keychain or the network ──
CMD="${1:-}"; [[ $# -gt 0 ]] && shift
ISSUE="" HARNESS="" BODY_FILE="" TARGET=""
case "$CMD" in
    -h|--help) "${RUN[@]}" sed -n '/^# fleet-linear.sh —/,/^# exit 1 (exit 2 for a usage error)/p' "$SELF" | "${RUN[@]}" sed 's/^# \{0,1\}//'; exit 0 ;;
    whoami) [[ $# -eq 0 ]] || usage "whoami takes no arguments" ;;
    comment)
        [[ $# -ge 1 ]] || usage "comment needs <LYS-n>"
        ISSUE="$1"; shift
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --harness) [[ $# -ge 2 ]] || usage "--harness needs a value"; HARNESS="$2"; shift 2 ;;
                --body-file) [[ $# -ge 2 ]] || usage "--body-file needs a value"; BODY_FILE="$2"; shift 2 ;;
                *) usage "unknown argument to comment" ;;
            esac
        done ;;
    state)
        [[ $# -eq 2 ]] || usage "state needs <LYS-n> and one state name"
        ISSUE="$1" TARGET="$2" ;;
    "") usage "no command" ;;
    *) usage "unknown command" ;;
esac
if [[ "$CMD" != whoami ]]; then
    [[ "$ISSUE" =~ ^[A-Z]{2,10}-[0-9]{1,7}$ ]] || refuse "issue id is not like LYS-123"
fi
if [[ "$CMD" == comment ]]; then
    case "$HARNESS" in
        claude|pi) ;;
        "") refuse "comment needs --harness <claude|pi>" ;;
        *) refuse "unknown harness (claude or pi)" ;;
    esac
    [[ -n "$BODY_FILE" ]] || refuse "comment needs --body-file <file>"
    [[ -f "$BODY_FILE" && -r "$BODY_FILE" ]] || refuse "body file is missing or unreadable"
    v="$("${RUN[@]}" "$PYTHON3" -I -c '
import sys
b = open(sys.argv[1], "rb").read(65537)
if len(b) > 65536: print("larger than 64 KiB"); sys.exit(1)
try: t = b.decode("utf-8")
except UnicodeDecodeError: print("not UTF-8"); sys.exit(1)
if "\0" in t: print("contains a NUL byte"); sys.exit(1)
if not t.strip(): print("empty"); sys.exit(1)
' "$BODY_FILE" 2>/dev/null)" || refuse "body file is ${v:-unusable}"
fi
if [[ "$CMD" == state ]]; then
    case "$TARGET" in
        "In Progress"|"In Review"|"Merged") ;;
        Done|Canceled|Cancelled|Backlog|Todo|Duplicate|Triage)
            refuse "state $TARGET is a human decision (Done = delivered, Todo = execution approval); the kit moves only In Progress, In Review, Merged" ;;
        *) refuse "unknown state (the kit moves only In Progress, In Review, Merged)" ;;
    esac
fi

# ── config: one read, both fields validated before the keychain ──
[[ -f "$CONF" && ! -L "$CONF" ]] || refuse "config file $CONF is missing (needs client_id= and scopes=)"
CONF_TEXT="$("${RUN[@]}" cat -- "$CONF" 2>/dev/null)" || refuse "config file $CONF cannot be read"
conf_field() {   # the last NAME=value line's value
    printf '%s\n' "$CONF_TEXT" | "${RUN[@]}" sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\\([^[:space:]#]*\\).*$/\\1/p" | "${RUN[@]}" tail -1
}
CLIENT_ID="$(conf_field client_id)"
[[ "$CLIENT_ID" =~ ^[0-9a-f]{32}$ ]] || refuse "field client_id in $CONF is missing or not 32 hex digits"
SCOPES="$(conf_field scopes)"
[[ "$SCOPES" == "$SCOPES_FIXED" ]] \
    || refuse "field scopes in $CONF must be exactly $SCOPES_FIXED (a different set replaces the app's credentials workspace-wide)"

SETTLE="${FLEET_LINEAR_REVOKE_SETTLE:-3}"
if ! [[ "$SETTLE" =~ ^[0-9]{1,2}$ ]] || (( 10#$SETTLE > 30 )); then
    refuse "FLEET_LINEAR_REVOKE_SETTLE must be a whole number of seconds from 0 to 30"
fi
SETTLE=$(( 10#$SETTLE ))
[[ "$LOG" == /*/* && "$LOG" != *[[:cntrl:]]* ]] || refuse "the write log path must be absolute"
STAMP="${LOG%/*}/last-revoke"

for t in "$SECURITY" "$CURL" "$PYTHON3"; do
    [[ -x "$t" ]] || refuse "required tool $t not found"
done
[[ -d "$EMPTY_HOME" && ! -L "$EMPTY_HOME" && ! -w "$EMPTY_HOME" ]] || refuse "$EMPTY_HOME is not an existing, unwritable directory"

# ── the write log: what was attempted, never the body or a credential ──
[[ "$CMD" == whoami ]] || WRITE=1
# shellcheck disable=SC2329  # called from the EXIT trap path
# state_dir — the log's directory, created 0700 (log and revoke stamp live there).
state_dir() {
    local dir="${LOG%/*}"
    [[ -n "$dir" && "$dir" != "$LOG" ]] || return 1
    ( umask 077; "${RUN[@]}" mkdir -p -- "$dir" ) 2>/dev/null || return 1
    "${RUN[@]}" chmod 700 "$dir" 2>/dev/null || true   # absolute (checked); BSD chmod takes no --
}
# shellcheck disable=SC2329  # called from the EXIT trap
log_write() {
    if ! state_dir || [[ -L "$LOG" ]]; then
        echo "fleet-linear: cannot write the log $LOG" >&2; return 0
    fi
    ( umask 077
      printf '%s\t%s\t%s\t%s\t%s\n' "$("${RUN[@]}" /bin/date -u +%Y-%m-%dT%H:%M:%SZ)" "$CMD" "$ISSUE" "${HARNESS:--}" "$1" >> "$LOG" ) 2>/dev/null \
        || { echo "fleet-linear: cannot write the log $LOG" >&2; return 0; }
    "${RUN[@]}" chmod 600 "$LOG" 2>/dev/null || true
}

# ── revoke on every exit path after the mint ──
# shellcheck disable=SC2329  # called from the EXIT trap
# revoke [quiet] — one attempt; `quiet` (the dead-on-arrival token) prints no
# failure line for 401, the expected answer for a token that never worked.
# The curl runs with INT/TERM/HUP ignored (inherited across exec), so a signal
# to the whole process group cannot cut the revoke short; --max-time bounds it.
revoke() {
    [[ -n "$TOKEN" ]] || return 0
    local code
    code="$(trap '' INT TERM HUP; printf '%s' "$TOKEN" | "${RUN[@]}" "$CURL" -q -sS --max-time 30 -o /dev/null -w '%{http_code}' -X POST \
        --data-urlencode token@- https://api.linear.app/oauth/revoke 2>/dev/null)" || code=""
    TOKEN=""   # cleared whatever the answer; one attempt, never retried
    if [[ "$code" != 200 && ! ( "${1:-}" == quiet && "$code" == 401 ) ]]; then
        echo "fleet-linear: revoking the token failed (HTTP ${code:-none}); it expires on its own in 30 days" >&2
    fi
    # The revoke stamp: empty, 0600, its mtime is the only content.
    if state_dir && [[ ! -L "$STAMP" ]]; then
        ( umask 077; "${RUN[@]}" touch -- "$STAMP" ) 2>/dev/null && "${RUN[@]}" chmod 600 "$STAMP" 2>/dev/null || true
    fi
    return 0
}
# settle_wait — before a mint: sleep until the revoke stamp is SETTLE seconds
# old. A missing, unreadable, symlinked or future-dated stamp means no wait.
settle_wait() {
    local rem
    [[ $SETTLE -gt 0 && -f "$STAMP" && ! -L "$STAMP" ]] || return 0
    rem="$("${RUN[@]}" "$PYTHON3" -I -c '
import os, sys, time
try: age = time.time() - os.stat(sys.argv[1]).st_mtime
except OSError: age = -1
s = float(sys.argv[2])
print("%.3f" % (s - age) if 0 <= age < s else "0")
' "$STAMP" "$SETTLE" 2>/dev/null)" || rem=0
    [[ "$rem" =~ ^[0-9]{1,2}(\.[0-9]{1,3})?$ && "$rem" != 0 ]] || return 0
    "${RUN[@]}" /bin/sleep "$rem" 2>/dev/null || true
}
# Signals are held (recorded, acted on later) from the mint request until
# TOKEN is assigned or the mint has failed; then the exiting traps return and
# a held signal exits, so the EXIT trap revokes whatever was minted.
hold_signals() { trap 'SIG_GOT=130' INT; trap 'SIG_GOT=143' TERM; trap 'SIG_GOT=129' HUP; }
release_signals() {
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    [[ -z "$SIG_GOT" ]] || exit "$SIG_GOT"
}
# shellcheck disable=SC2329  # called from the EXIT trap
on_exit() {
    local rc=$?
    trap - EXIT INT TERM HUP
    revoke
    if [[ -n "$WRITE" ]]; then
        if [[ $rc -eq 0 ]]; then log_write "${RESULT:-ok}"; else log_write "failed(exit $rc)"; fi
    fi
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# ── the secret: command substitution, then only curl's stdin ──
# mint — one client-credentials token into TOKEN (or a refusal). The secret is
# read from the keychain for each mint and cleared right after its one use.
mint() {
settle_wait
SECRET="$("${SECRUN[@]}" "$SECURITY" find-generic-password -s "$ITEM" -w 2>/dev/null)" || SECRET=""
[[ -n "$SECRET" ]] || refuse "keychain item $ITEM is missing or empty"
[[ "$SECRET" =~ ^[A-Za-z0-9_.~-]{8,255}$ ]] || { SECRET=""; refuse "keychain item $ITEM does not hold a client secret of the expected form"; }
hold_signals
# The mint's curl and the parser run with INT/TERM/HUP ignored: a signal to
# the whole process group (Ctrl-C, a supervisor) must not end curl after
# Linear issued the token and before this shell has it. The parent recorded
# the signal (hold_signals) and exits after TOKEN is set, through the revoke.
RESP="$(trap '' INT TERM HUP; printf '%s' "$SECRET" | "${RUN[@]}" "$CURL" -q -sS --max-time 30 -w '\n%{http_code}' -X POST \
    --data-urlencode grant_type=client_credentials --data-urlencode "client_id=$CLIENT_ID" --data-urlencode "scope=$SCOPES" \
    --data-urlencode client_secret@- https://api.linear.app/oauth/token 2>/dev/null)" || { SECRET=""; release_signals; refuse "the Linear token request failed (network or curl error)"; }
SECRET=""
# The response is read by python; the token comes back alone on stdout, or a
# reason (exit 1). A token is set into TOKEN only after its form is checked.
# Issuance failures are classified (rate-limited, rejected, not JSON, no
# token): one fixed line, the error code at most (40 safe characters), never
# the body; no retry, nothing written to Linear.
v="$(trap '' INT TERM HUP; printf '%s' "$RESP" | "${RUN[@]}" "$PYTHON3" -I -c '
import json, re, sys
raw = sys.stdin.read()
body, _, code = raw.rpartition("\n")
code = re.sub(r"[^0-9]", "", code)[:3] or "none"
def bad(cls, err=None):
    e = re.sub(r"[^A-Za-z0-9_.-]", "", str(err))[:40] if err else ""
    sys.stdout.write("token request failed: %s (HTTP %s%s); not retried\n" % (cls, code, (", error " + e) if e else "")); sys.exit(1)
try: d = json.loads(body)
except Exception: d = None
err = d.get("error") if isinstance(d, dict) else None
errtext = (str(err) + " " + str(d.get("error_description", "") if isinstance(d, dict) else "")).lower()
if code == "429" or "rate" in errtext or "limit" in errtext: bad("rate-limited", err)
if code in ("401", "403") or err in ("invalid_client", "invalid_scope", "unauthorized_client", "invalid_grant", "access_denied"):
    bad("rejected by Linear (client or scope)", err)
if d is None: bad("the answer is not JSON")
t = d.get("access_token") if isinstance(d, dict) else None
if not code.startswith("2") or not isinstance(t, str) or not t: bad("no access token in the answer", err)
if not re.fullmatch(r"[A-Za-z0-9_.~-]{20,2048}", t): bad("the token has unexpected characters")
print(t)
')" || { RESP=""; release_signals; refuse "${v:-token request failed: no access token in the answer; not retried}"; }
RESP=""
TOKEN="$v"; v=""
release_signals
}

# gql KIND [ARGS...] — one GraphQL request (python builds it with variables),
# the token as a header on curl's stdin; prints the body then the HTTP status.
# shellcheck disable=SC2016  # the python program is literal by design
gql() {
    local req
    req="$("${RUN[@]}" "$PYTHON3" -I -c '
import json, sys
kind, args = sys.argv[1], sys.argv[2:]
Q = {
 "whoami": ("query { viewer { name app } }", lambda: {}),
 "issue": ("query($id: String!) { issue(id: $id) { id identifier team { id states(first: 100) { nodes { id name } } } } }",
           lambda: {"id": args[0]}),
 "comment": ("mutation($input: CommentCreateInput!) { commentCreate(input: $input) { success comment { url } } }",
             lambda: {"input": {"issueId": args[0], "body": "Engineering agent (%s orchestrator):\n\n%s" % (
                 args[1], open(args[2], "rb").read(65536).decode("utf-8"))}}),
 "state": ("mutation($id: String!, $stateId: String!) { issueUpdate(id: $id, input: {stateId: $stateId}) { success issue { identifier state { name } } } }",
           lambda: {"id": args[0], "stateId": args[1]}),
}
q, var = Q[kind]
sys.stdout.write(json.dumps({"query": q, "variables": var()}))
' "$@")" || return 1
    printf 'Authorization: Bearer %s\nContent-Type: application/json\n' "$TOKEN" \
        | "${RUN[@]}" "$CURL" -q -sS --max-time 30 -X POST -H @- -w '\n%{http_code}' \
            --data-binary @/dev/fd/3 https://api.linear.app/graphql 2>/dev/null 3<<<"$req"
}
# answer KIND [ARGS...] — read gql output on stdin; one validated value on
# stdout, or one reason (exit 1). Response text is untrusted data.
answer() {
    "${RUN[@]}" "$PYTHON3" -I -c '
import json, re, sys
kind, args = sys.argv[1], sys.argv[2:]
raw = sys.stdin.read()
body, _, code = raw.rpartition("\n")
def c(s): return re.sub(r"[^ -~]", "?", str(s))[:200]
def bad(m): sys.stdout.write(c(m) + "\n"); sys.exit(1)
def dead(): sys.stdout.write("Linear rejected the token (authentication error, HTTP %s); not re-minted\n" % c(code.strip()[:3])); sys.exit(3)
def forbidden(): bad("Linear refused the request (not permitted, HTTP %s)" % code.strip()[:3])
# Only HTTP 401 or a GraphQL AUTHENTICATION_ERROR / UNAUTHENTICATED code means
# the token itself is dead (exit 3). 403 / FORBIDDEN is a valid token that is
# not allowed to do this: an ordinary final error.
if code.strip()[:3] == "401": dead()
if code.strip()[:3] == "403": forbidden()
try: d = json.loads(body)
except Exception: bad("Linear answered with something that is not JSON (HTTP %s)" % code.strip()[:3])
if not isinstance(d, dict): bad("Linear answered with an unexpected document")
errs = d.get("errors") if isinstance(d.get("errors"), list) else []
e = errs[0] if errs and isinstance(errs[0], dict) else {}
ecode = str((e.get("extensions") or {}).get("code", "") if isinstance(e.get("extensions"), dict) else "")
emsg = str(e.get("message", ""))
if ecode.upper() in ("AUTHENTICATION_ERROR", "UNAUTHENTICATED"): dead()
if ecode.upper() == "FORBIDDEN": forbidden()
if d.get("errors"):
    bad("Linear GraphQL error: %s" % (emsg if e else d.get("errors")))
if not code.strip().startswith("2"): bad("Linear answered HTTP %s" % code.strip()[:3])
data = d.get("data") if isinstance(d.get("data"), dict) else {}
if kind == "whoami":
    v = data.get("viewer") or {}
    if not isinstance(v, dict) or not isinstance(v.get("name"), str): bad("Linear returned no viewer")
    print("identity: %s (app: %s)" % (c(v["name"]), "yes" if v.get("app") is True else "no"))
elif kind == "issue":
    i = data.get("issue") or {}
    if not isinstance(i, dict) or not isinstance(i.get("id"), str): bad("Linear has no issue %s" % args[0])
    if i.get("identifier") != args[0]: bad("Linear returned a different issue than %s" % args[0])
    uuid = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
    if not re.fullmatch(uuid, i["id"]): bad("Linear returned an unusable issue id")
    out = [i["id"]]
    if len(args) > 1:
        nodes = (((i.get("team") or {}).get("states") or {}).get("nodes")) or []
        hits = [n for n in nodes if isinstance(n, dict) and n.get("name") == args[1]]
        if len(hits) != 1 or not isinstance(hits[0].get("id"), str) or not re.fullmatch(uuid, hits[0]["id"]):
            bad("the team of the issue has %d states named %s" % (len(hits), args[1]))
        out.append(hits[0]["id"])
    print(" ".join(out))
elif kind == "comment":
    r = data.get("commentCreate") or {}
    u = ((r.get("comment") or {}).get("url")) if isinstance(r, dict) else None
    if not (isinstance(r, dict) and r.get("success") is True and isinstance(u, str) and re.fullmatch(r"https://linear\.app/[A-Za-z0-9/#._~-]{1,300}", u)):
        bad("Linear did not confirm the comment")
    print(u)
elif kind == "state":
    r = data.get("issueUpdate") or {}
    i = (r.get("issue") or {}) if isinstance(r, dict) else {}
    if not (r.get("success") is True and i.get("identifier") == args[0] and (i.get("state") or {}).get("name") == args[1]):
        bad("Linear did not confirm the state change")
    print("ok")
' "$@"
}

# first_request — the invocation's first request (always a read); sets OUT.
# Returns 0, 3 (authentication error) or 1 (anything else, OUT = the reason).
first_request() {
    local rc=0
    RESP="$(gql "${FIRST_GQL[@]}")" || { OUT="the Linear API call failed (network or curl error)"; return 1; }
    OUT="$(printf '%s' "$RESP" | answer "${FIRST_ANS[@]}")" || rc=$?
    return $rc
}
case "$CMD" in
    whoami) FIRST_GQL=(whoami) FIRST_ANS=(whoami) ;;
    comment) FIRST_GQL=(issue "$ISSUE") FIRST_ANS=(issue "$ISSUE") ;;
    state) FIRST_GQL=(issue "$ISSUE") FIRST_ANS=(issue "$ISSUE" "$TARGET") ;;
esac

mint
rc=0; first_request || rc=$?
if [[ $rc -eq 3 ]]; then
    # Dead on arrival: this token never worked, so it is dropped without a
    # revoke; one replacement after the settle time, the read repeated.
    DOA_CODE="none"; [[ "$OUT" =~ HTTP\ ([0-9]{3}) ]] && DOA_CODE="${BASH_REMATCH[1]}"
    revoke quiet   # one quiet attempt; it also touches the stamp mint waits on
    mint
    echo "fleet-linear: the first token was rejected on arrival (HTTP $DOA_CODE); minted one replacement" >&2
    rc=0; first_request || rc=$?
fi
[[ $rc -eq 0 ]] || refuse "$OUT"

case "$CMD" in
    whoami)
        echo "$OUT" ;;
    comment)
        ISSUE_UUID="$OUT"
        RESP="$(gql comment "$ISSUE_UUID" "$HARNESS" "$BODY_FILE")" || refuse "the Linear API call failed (network or curl error)"
        OUT="$(printf '%s' "$RESP" | answer comment)" || refuse "$OUT"
        RESULT="ok"
        echo "comment: $ISSUE $OUT" ;;
    state)
        ISSUE_UUID="${OUT%% *}" STATE_ID="${OUT#* }"
        RESP="$(gql state "$ISSUE_UUID" "$STATE_ID")" || refuse "the Linear API call failed (network or curl error)"
        OUT="$(printf '%s' "$RESP" | answer state "$ISSUE" "$TARGET")" || refuse "$OUT"
        RESULT="ok"
        echo "state: $ISSUE -> $TARGET" ;;
esac
exit 0
