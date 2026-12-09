#!/usr/bin/env bash
#
# drivers/rex.sh — fleet driver for Rex, "the multiplexer for all work"
# (superlogical.com/rex), LYS-725 phase 1: workers on THIS machine's LOCAL Rex
# server. Contract: drivers/_contract.sh. Compatibility record: drivers/rex.env
# (API fingerprint + program_status; the version is information only,
# LYS-727). Implements all five operations with the
# rex CLI; every call passes --autostart=false (this driver never starts,
# stops or restarts a Rex server — the Rex app owns it) and names its target
# by full id (-s session:<uuid> -b block:<uuid>), never by label or by the
# caller's REX_SESSION / REX_BLOCK.
#
#   spawn   worktree via bin/dispatch.sh (origin's default branch, no upstream,
#           refuses an existing branch — same rules as herdr, including the
#           symlinked-.agent refusals), spec copied to <worktree>/.agent/SPEC.md,
#           then ONE Rex session per worker: `rex new <label> -c <worktree>
#           --keep-open --json -- <launch argv>`. Rex EXECS the argv (it is not
#           typed into a shell; argv arrives byte-exact, verified live with
#           quotes, $, backticks, newlines and emoji), so there is no shell
#           line limit; the one limit is Rex's 64 KiB control message for the
#           whole encoded request, which the short preamble stays far below.
#           The agent is the tier's CLI (claudeAgent -> claude, codex -> codex)
#           with --model pinned, permission mode ${FLEET_REX_PERMISSION_MODE:-auto}
#           (meanings as in drivers/herdr.sh) and, for claude,
#           --settings drivers/rex-claude-settings.json (the OSC 7501 status
#           hooks, see drivers/rex-status.sh). `--agent pi` (LYS-771) runs
#           bin/pi-worker.sh instead, with the route as plain arguments (no
#           secret: the keychain item NAME, never a key); that script reads the
#           key or probes LM Studio inside the worker's own process, then execs
#           pi. It needs the route from launch-worker.sh in the environment
#           (FLEET_ROUTE_HARNESS/PROVIDER/UPSTREAM/KEY, FLEET_DATA_CLASS) and
#           refuses with exit 2, before any rex call, when they are missing or
#           inconsistent. Pi reports its own OSC 7501 program status (pi 1.7.0
#           docs/terminal-setup.md "Program status"; pi-worker.sh sets
#           PI_PROGRAM_STATUS=1), so state maps a Pi worker like claude. The
#           opening prompt is a short
#           preamble naming the branch and worktree, ".agent/SPEC.md is your
#           spec" and "do not rename this Rex session". `rex new` never asks an
#           app to show or focus the session.
#           Launch confirmation comes from what Rex reports, never from a
#           readiness timeout: the block's `process` is sampled for a few
#           seconds — program exited -> LAUNCH FAILED with last_exit and the
#           screen tail; still running -> launched (exit 0), with a
#           `BLOCKED at startup` note when a status record says blocked or the
#           screen shows Claude's folder-trust dialog. A watch window that
#           ends with the agent still running is a launch, never a failure.
#   state   `process` + `program_status` -> rex_map_state (table below).
#   output  `rex capture --trim --unwrap`, last ${FLEET_REX_OUTPUT_LINES:-1000}
#           lines (0 = all). Works on a kept-open block whose program exited.
#   prompt  the turn as terminal PASTE events (`rex api call block.event`, JSON
#           built from a file by python and fed on stdin — never argv), in
#           chunks under the 64 KiB request cap, then Enter (`rex send-key`).
#           A paste is bracketed when the program enabled bracketed paste, so
#           a multi-line turn reaches claude as ONE turn; plain `rex send`
#           types the text and every newline would submit (tested live, see
#           SUMMARY). Refused when the program has bracketed paste off and the
#           turn has a newline, and when the worker reports `blocked`.
#           Refused (exit 1, nothing sent) without this driver's launch record
#           for the handle's session (see "Launch records").
#   blockinfo (LYS-794) one line `kind=<human|transient|unknown|none>
#           reason=<token>` from program_status and, for the folder-trust
#           dialog, the screen (classify_block below). `transient` only from
#           the class token drivers/rex-status.sh puts at the START of its
#           StopFailure record, decided from Claude Code's structured error
#           fields; the list of transient tokens is REX_RETRY_TRANSIENT_CLASSES.
#           Nothing is ever inferred from message text: no token (an older
#           hook, Pi's own reports, codex) is `unknown`, so Pi blocks are never
#           retried. Read-only, no launch record needed (like state).
#   retry   (LYS-794) ONE fixed turn (REX_RETRY_TURN) to a worker whose kind is
#           `transient` right now: launch record + pid as for prompt, the kind
#           re-read, then — as the last thing before the paste —
#           program_status read again; only if the root record is still the
#           SAME transient record (same fingerprint) are the paste and Enter
#           sent, back to back, with nothing in between that can refuse (a
#           refused retry leaves no text in the worker's input; a failed paste
#           sends no Enter). Right
#           after Enter the kind is read once more; a human block there prints
#           a `WARNING:` line and exits 1. Refused (one `REFUSED:` line naming
#           kind and token, exit 1, nothing sent) when anything else holds,
#           including ANY record waiting on a human. `--check` does every check
#           and sends nothing. Bounds (2 per task, FLEET_RETRY_MIN_WAIT) live in
#           the ledger; bin/fleet-ctl.sh retry runs check -> ledger -> send.
#           Never changes route, provider, key or model; takes no caller text.
#           RESIDUAL RISK, accepted: a retry sends Enter. If a permission prompt
#           appears in the instant between the last check and the end of the
#           paste-and-Enter, that Enter can answer it. The checks make this unlikely, not impossible
#           — and a retry is only attempted when the turn has already stopped
#           on an API error, when no tool call is pending.
#   kill    closes the WORKER'S BLOCK by id (`rex block close -s session:<id>
#           block:<id>`), never the session wholesale: a block another client
#           added to the session survives. The session is removed (`rex kill`)
#           only when that left it with no blocks — Rex keeps an emptied
#           session (checked live). Requires the launch record and the pid
#           second factor (prove_worker); otherwise REFUSED, exit 1, nothing
#           closed. Idempotent (worker already gone -> exit 0) and removes the
#           record once the worker is gone. Never touches the worktree, the Rex
#           server, or any other session.
#
# Handle: rex:<sessionUuid>/<blockUuid>/<pid>[@unix://<socket>]
#   Rex ids never change and are never reused (Rex docs, "The CLI"), so the
#   handle survives the session being renamed (the label is display only).
#   <pid> is the agent's process id in the block (the launch wrapper execs the
#   agent, so it keeps the pid; 0 = not recorded): if the block ever runs a
#   different process — e.g. a session restored after a Rex server restart —
#   the worker reads `dead` instead of someone else's program reading as ours.
#   The @server part is present only when FLEET_REX_SERVER named a non-default
#   server at spawn; later calls use it from the handle, never from the
#   environment.
#   A handle is only a string and proves nothing on its own: it names Rex
#   objects, and ANY real session's ids and pid make a self-consistent one.
#   Ownership comes from the launch record below, never from the handle.
#
# Launch records (provenance; FOLLOWUP-2):
#   ${FLEET_REX_STATE_DIR:-$HOME/.local/state/fleet-rex}/<sessionUuid>
#   written by spawn right after `rex new` returns the ids (temp file +
#   rename, file 0600, directory 0700): block=, server= (`local` for the
#   default server), label=, worktree=, created=. Only this driver writes them,
#   so a record means "this driver launched this session". kill and prompt
#   REQUIRE the record for the handle's session, with block and server equal
#   to the handle's; no record or a mismatch -> REFUSED, exit 1, nothing sent
#   or closed, with the manual command for a human. state and output stay
#   read-only and need none. kill deletes the record once the worker is gone,
#   including the already-gone path. A leftover record for a session that
#   vanished some other way is harmless: Rex never reuses a session id, so it
#   can never authorise anything else (delete it by hand if you like). This
#   also closes the follow-up-1 gap where an exited single-block session was
#   "proven" by shape alone: without a record nothing is ever closed.
#
# Environment:
#   FLEET_REX_BIN              rex CLI (default: `rex` on PATH, else the Rex
#                              Beta.app bundle path; rex_resolve_bin)
#   FLEET_REX_SERVER           unix:// address of a non-default server (tests,
#                              development). Unset = the local Rex server. A
#                              host label or a network address is refused:
#                              "remote Rex hosts are not supported yet (LYS-725
#                              phase 2)".
#   FLEET_REX_PERMISSION_MODE  claude --permission-mode (default auto); pi
#                              accepts only auto (Pi has no permission modes)
#   FLEET_ROUTE_HARNESS / FLEET_ROUTE_PROVIDER / FLEET_ROUTE_UPSTREAM /
#   FLEET_ROUTE_KEY / FLEET_DATA_CLASS
#                              the route, from launch-worker.sh; read for
#                              --agent pi only (see spawn above)
#   FLEET_REX_OUTPUT_LINES     lines `output` prints (default 1000, 0 = all)
#   FLEET_REX_CONFIRM_SECS     launch watch window for claude (default 20)
#   FLEET_REX_STATE_DIR        launch records (default ~/.local/state/fleet-rex)
#   REX_SERVER / REX_SESSION / REX_BLOCK / REX_CLIENT are unset on entry: a
#   driver call never inherits the caller's Rex context.
#
# ── State mapping (rex 0.1.0-preview.18, API revision 13) ────────────────────
# Sources: the block's `process` (child pid, last_exit) and `program_status`
# (OSC 7501 records: root record = no id, child records = ids like build/test;
# state idle | working | done | blocked | error, and Rex says "treat a value
# you don't know as idle"). Per the protocol, working/blocked records are
# dropped when the program exits; done/error survive it (verified live).
# Checked in this order; the first matching row wins.
#   session or block gone (rex exit 3, "... not found") ................ dead
#   block runs another process than the spawned pid ..................... dead
#   process exited (last_exit set; the block is kept open) .............. dead
#     (a surviving `done` record does not matter once the agent is gone)
#   any record (root or child) blocked .................................. blocked
#     the agent's own hook reported a permission prompt / question
#   root error .......................................................... blocked
#     DECISION: the program positively reports it failed and STOPPED (for
#     claude: StopFailure, an API error such as rate_limit or
#     authentication_failed ended the turn) while its process is alive. Not
#     `dead` (it can be re-prompted), not `done` (it finished nothing), and
#     not `working` (it will not continue on its own): it waits on someone,
#     which is what `blocked` means to the orchestrator. It is explicit, never
#     guessed. The record's msg is printed on stderr.
#   root done (nothing blocked) ......................................... done
#     claude's Stop hook: the turn finished. Still only a claim — verify
#     SUMMARY.md, git log and gates first.
#   root idle ........................................................... working
#     at rest but never reported finished work (fresh start, interrupted).
#   root working ........................................................ working
#   no record at all (no hook has fired, or a server without program_status) working
#   several records: child records count only when blocked (any blocked ->
#     blocked); a child done/error/idle/working never decides  ......... working
#   root state unknown / empty .......................................... working
# A server without the program_status method (older than the feature) still
# answers working | dead from `process` and says so once on stderr.
# A rex call that fails for any other reason exits 1 and prints no state.

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=_contract.sh
source "$KIT_ROOT/drivers/_contract.sh"
isolate_git

OP="${1:-}"
[[ $# -gt 0 ]] && shift
case "$OP" in
    spawn|prompt|state|output|kill|blockinfo|retry) ;;
    *) echo "usage: drivers/rex.sh spawn|prompt|state|output|kill|blockinfo|retry ..." >&2; exit "$FLEET_EXIT_USAGE" ;;
esac
fleet_require_caller rex "$OP"

# shellcheck source=rex.env
source "$KIT_ROOT/drivers/rex.env"

# Never let an inherited Rex context pick the server, session or block.
unset REX_SERVER REX_SESSION REX_BLOCK REX_CLIENT

UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
SID="" BID="" HPID="" SERVER=""
if [[ "$OP" != "spawn" ]]; then
    HID="$(fleet_handle_id rex "${1:-}")"
    CORE="$HID"
    if [[ "$HID" == *@* ]]; then
        CORE="${HID%%@*}"
        SERVER="${HID#*@}"
        if ! FLEET_REX_SERVER="$SERVER" rex_server_address >/dev/null 2>&1 || [[ -z "$SERVER" ]]; then
            echo "error: malformed rex handle '${1:-}' (server part must be a unix:// address)" >&2
            exit "$FLEET_EXIT_USAGE"
        fi
    fi
    IFS=/ read -r SID BID HPID EXTRA <<<"$CORE"
    if [[ -n "${EXTRA:-}" || ! "$SID" =~ $UUID_RE || ! "$BID" =~ $UUID_RE || ! "$HPID" =~ ^[0-9]+$ ]]; then
        echo "error: malformed rex handle '${1:-}' (expected rex:<sessionUuid>/<blockUuid>/<pid>[@unix://<socket>])" >&2
        exit "$FLEET_EXIT_USAGE"
    fi
    if [[ "$OP" == "prompt" && $# -lt 2 ]]; then
        echo "usage: drivers/rex.sh prompt <handle> <text|->" >&2; exit "$FLEET_EXIT_USAGE"
    fi
    if [[ "$OP" == "retry" && ! ( $# -eq 1 || ( $# -eq 2 && "${2:-}" == "--check" ) ) ]] \
        || [[ "$OP" == "blockinfo" && $# -ne 1 ]]; then
        echo "usage: drivers/rex.sh blockinfo <handle> | drivers/rex.sh retry <handle> [--check]" >&2; exit "$FLEET_EXIT_USAGE"
    fi
else
    set +e
    SERVER="$(rex_server_address)"
    RC=$?
    set -e
    [[ $RC -eq 0 ]] || exit "$FLEET_EXIT_USAGE"
fi
SERVER_DESC="${SERVER:-the local Rex server}"

if ! REX_BIN="$(rex_resolve_bin)"; then
    if [[ -n "${FLEET_REX_BIN:-}" ]]; then
        echo "error: FLEET_REX_BIN='$FLEET_REX_BIN' is not an executable rex CLI" >&2
    else
        echo "error: rex CLI not found: not on PATH and not at '${FLEET_REX_APP_BIN:-$REX_APP_BIN_DEFAULT}'. Install Rex Beta.app (last verified with rex ${REX_VERIFIED_VERSION}; see computers.md), or set FLEET_REX_BIN." >&2
    fi
    exit 1
fi

# rx ARGS... — run `rex --autostart=false [-S server] ARGS`. Sets RX_RC,
# RX_OUT (stdout) and RX_ERR (stderr). Never exits.
RX_RC=0 RX_OUT="" RX_ERR=""
rx() {
    local errf
    errf="$(mktemp "${TMPDIR:-/tmp}/rex-driver.XXXXXX")"
    RX_RC=0
    if [[ -n "$SERVER" ]]; then
        RX_OUT="$("$REX_BIN" --autostart=false -S "$SERVER" "$@" 2>"$errf")" || RX_RC=$?
    else
        RX_OUT="$("$REX_BIN" --autostart=false "$@" 2>"$errf")" || RX_RC=$?
    fi
    RX_ERR="$(cat "$errf")"
    rm -f "$errf"
}
# rx_in FILE ARGS... — rx with stdin from FILE.
rx_in() {
    local in="$1"; shift
    local errf
    errf="$(mktemp "${TMPDIR:-/tmp}/rex-driver.XXXXXX")"
    RX_RC=0
    if [[ -n "$SERVER" ]]; then
        RX_OUT="$("$REX_BIN" --autostart=false -S "$SERVER" "$@" <"$in" 2>"$errf")" || RX_RC=$?
    else
        RX_OUT="$("$REX_BIN" --autostart=false "$@" <"$in" 2>"$errf")" || RX_RC=$?
    fi
    RX_ERR="$(cat "$errf")"
    rm -f "$errf"
}

# rx_fail WHAT — report a failed rex call and exit 1. Exit 4 from rex means
# no server answered; the fix is the Rex app, never this driver.
rx_fail() {
    if [[ $RX_RC -eq 4 ]]; then
        echo "error: rex $1: no Rex server reachable at $SERVER_DESC — open Rex (the app starts and owns the local server; this driver never starts one). ${RX_ERR}" >&2
    else
        echo "error: rex $1 failed (exit $RX_RC) on $SERVER_DESC: ${RX_ERR:-$RX_OUT}" >&2
    fi
    exit 1
}

# jfields PATH... — print each dotted PATH from the JSON on stdin, one per
# line ('' for null/missing; true/false; objects/lists as compact JSON; other
# values with control characters replaced).
jfields() {
    python3 -c '
import json, re, sys
d = json.load(sys.stdin)
for path in sys.argv[1:]:
    v = d
    for key in path.split("."):
        v = v.get(key) if isinstance(v, dict) else None
    if v is None:
        print("")
    elif v is True or v is False:
        print("true" if v else "false")
    elif isinstance(v, (dict, list)):
        print(json.dumps(v, separators=(",", ":")))
    else:
        print(re.sub(r"[\x00-\x1f]", " ", str(v)))
' "$@"
}

block_call() {   # block_call METHOD — rex block call on the handle's block
    rx block call -s "session:$SID" -b "block:$BID" "$1"
}

# locate — read the block's process. Sets PRESENT=true|false, EXITED=true|false,
# CHILD_PID, EXIT_JSON, OTHER_NOTE. Exits 1 on any failure other than "gone".
PRESENT=false EXITED=false CHILD_PID="" EXIT_JSON="" OTHER_NOTE=""
locate() {
    PRESENT=false EXITED=false CHILD_PID="" EXIT_JSON="" OTHER_NOTE=""
    block_call process
    if [[ $RX_RC -eq 3 ]]; then
        return 0                       # session or block not found
    fi
    [[ $RX_RC -eq 0 ]] || rx_fail "block call process (session:$SID block:$BID)"
    local f
    f="$(jfields last_exit child.pid child.name <<<"$RX_OUT")" \
        || { echo "error: rex block call process: unreadable response: ${RX_OUT:0:300}" >&2; exit 1; }
    EXIT_JSON="$(sed -n 1p <<<"$f")"
    CHILD_PID="$(sed -n 2p <<<"$f")"
    if [[ -n "$EXIT_JSON" ]]; then
        PRESENT=true EXITED=true
        return 0
    fi
    if [[ "$HPID" != 0 && -n "$CHILD_PID" && "$CHILD_PID" != "$HPID" ]]; then
        OTHER_NOTE="block:$BID now runs pid $CHILD_PID ($(sed -n 3p <<<"$f")), not the spawned pid $HPID — the agent this handle launched is gone (session restored after a Rex server restart?)"
        return 0
    fi
    PRESENT=true
}

# read_status — program_status of the block. Sets ROOT_STATE, OTHER_STATES,
# STATUS_NOTE (blocked/error msg for stderr), STATUS_AVAILABLE=true|false,
# STATUS_GONE=true when the block vanished meanwhile. Exits 1 on failure.
ROOT_STATE="" OTHER_STATES="" STATUS_NOTE="" STATUS_AVAILABLE=true STATUS_GONE=false
read_status() {
    ROOT_STATE="" OTHER_STATES="" STATUS_NOTE="" STATUS_AVAILABLE=true STATUS_GONE=false
    block_call program_status
    if [[ $RX_RC -eq 3 ]]; then
        STATUS_GONE=true; return 0
    fi
    if [[ $RX_RC -ne 0 ]]; then
        if [[ "$RX_ERR" == *'has no method "program_status"'* ]]; then
            STATUS_AVAILABLE=false; return 0
        fi
        rx_fail "block call program_status (session:$SID block:$BID)"
    fi
    local parsed
    parsed="$(python3 -c '
import json, re, sys
d = json.load(sys.stdin)
recs = d.get("records")
if not isinstance(recs, list):
    sys.exit(2)
root, others, notes = "", [], []
for r in recs:
    if not isinstance(r, dict):
        continue
    st = re.sub(r"[^a-z]", "", str(r.get("state") or "").lower())[:16] or "unknown"
    if r.get("id"):
        others.append(st)
    else:
        root = st
    if st in ("blocked", "error"):
        what = st + ("/" + re.sub(r"[^a-z]", "", str(r.get("kind"))) if r.get("kind") else "")
        msg = re.sub(r"[\x00-\x1f\x7f-\x9f]", " ", str(r.get("msg") or ""))[:200]
        notes.append("%s%s%s" % (what, " [" + re.sub(r"[^A-Za-z0-9_./+-]", "", str(r.get("id"))) + "]" if r.get("id") else "", ": " + msg if msg else ""))
print(root)
print(" ".join(others))
print("; ".join(notes))
' <<<"$RX_OUT")" || { echo "error: rex block call program_status: unreadable response: ${RX_OUT:0:300}" >&2; exit 1; }
    ROOT_STATE="$(sed -n 1p <<<"$parsed")"
    OTHER_STATES="$(sed -n 2p <<<"$parsed")"
    STATUS_NOTE="$(sed -n 3p <<<"$parsed")"
}

# ── launch records (see header) ──
REX_STATE_DIR="${FLEET_REX_STATE_DIR:-$HOME/.local/state/fleet-rex}"
# ensure_state_dir — create the record directory 0700; refuse a symlink, a
# non-directory or one not owned by this user. Returns 1 with REC_WHY set.
ensure_state_dir() {
    REC_WHY=""
    if [[ -L "$REX_STATE_DIR" || ( -e "$REX_STATE_DIR" && ! -d "$REX_STATE_DIR" ) ]]; then
        REC_WHY="$REX_STATE_DIR is a symlink or not a directory"; return 1
    fi
    if [[ ! -d "$REX_STATE_DIR" ]]; then
        ( umask 077 && mkdir -p "$REX_STATE_DIR" ) || { REC_WHY="cannot create $REX_STATE_DIR"; return 1; }
    fi
    [[ -O "$REX_STATE_DIR" ]] || { REC_WHY="$REX_STATE_DIR is not owned by $(id -un)"; return 1; }
    chmod 700 "$REX_STATE_DIR" || { REC_WHY="cannot chmod 700 $REX_STATE_DIR"; return 1; }
}
# write_record — record the session spawn just created (SID, BID, SERVER,
# LABEL, WT_PATH). Temp file + rename inside the 0700 directory.
write_record() {
    ensure_state_dir || return 1
    local tmp
    tmp="$(mktemp "$REX_STATE_DIR/.rec.XXXXXX")" || return 1
    chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
    if ! printf 'block=%s\nserver=%s\nlabel=%s\nworktree=%s\ncreated=%s\n' \
            "$BID" "${SERVER:-local}" "$LABEL" "$WT_PATH" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$tmp" \
        || ! mv -f "$tmp" "$REX_STATE_DIR/$SID"; then
        rm -f "$tmp"; return 1
    fi
}
# read_record — REC=ok|none|bad and REC_WHY for the handle's session.
REC="" REC_WHY=""
read_record() {
    local f="$REX_STATE_DIR/$SID" rb rs
    REC=bad REC_WHY=""
    if [[ ! -e "$f" && ! -L "$f" ]]; then
        REC=none
        REC_WHY="no fleet launch record for session:$SID ($f) — this driver did not launch it, or its record was removed"
        return 0
    fi
    if [[ -L "$f" || ! -f "$f" || ! -O "$f" ]]; then
        REC_WHY="the launch record $f is not a regular file owned by $(id -un)"; return 0
    fi
    # Re-checked on every use, not only at spawn (FOLLOWUP-3 #1): a record is
    # only trusted while nobody else could have written it — the directory a
    # real directory owned by this user, neither it nor the file group- or
    # world-writable.
    local why
    why="$(python3 -c '
import os, stat, sys
d, f = sys.argv[1], sys.argv[2]
ds = os.lstat(d)
if stat.S_ISLNK(ds.st_mode) or not stat.S_ISDIR(ds.st_mode):
    print("the launch record directory %s is not a real directory" % d)
elif ds.st_uid != os.getuid():
    print("the launch record directory %s is not owned by you" % d)
elif ds.st_mode & 0o022:
    print("the launch record directory %s is group- or world-writable (mode %04o)" % (d, stat.S_IMODE(ds.st_mode)))
elif os.lstat(f).st_mode & 0o022:
    print("the launch record %s is group- or world-writable (mode %04o)" % (f, stat.S_IMODE(os.lstat(f).st_mode)))
' "$REX_STATE_DIR" "$f" 2>/dev/null)" || why="the launch record $f could not be checked"
    if [[ -n "$why" ]]; then
        REC_WHY="$why — fix it with chmod 700 on the directory / 600 on the file, after checking nobody else wrote it"; return 0
    fi
    rb="$(sed -n 's/^block=//p' "$f" | head -1)"; rs="$(sed -n 's/^server=//p' "$f" | head -1)"
    if [[ "$rb" != "$BID" ]]; then
        REC_WHY="the launch record for session:$SID names block:${rb:-?}, not the handle's block:$BID"; return 0
    fi
    if [[ "$rs" != "${SERVER:-local}" ]]; then
        REC_WHY="the launch record for session:$SID names server '${rs:-?}', not the handle's '${SERVER:-local}'"; return 0
    fi
    REC=ok
}
remove_record() {   # only a regular file named for this session
    local f="$REX_STATE_DIR/$SID"
    [[ -f "$f" && ! -L "$f" ]] && rm -f "$f"
    return 0
}

# prove_worker — may kill act on this handle? Sets PROOF and PROOF_WHY:
#   ok        the worker's block is present; close it
#   blockgone the record matches, the session exists, the worker's block is
#             already closed (the session lingers, possibly with other blocks)
#   gone      the session no longer exists
#   refused   PROOF_WHY says why; nothing may be closed
# Factor 1, provenance: the launch record (read_record) must exist and match
# the handle. A missing record on a session that no longer exists is "gone"
# (nothing to do — keeps kill idempotent after the record was removed).
# Factor 2, the pid: a different live pid (a session restored after a Rex
# server restart, possibly running an agent without its pinned model) or a
# handle with no recorded pid (0) while something runs is refused. An exited
# block is fine: the record proves it is ours, and nothing running is lost.
PROOF="" PROOF_WHY="" BLOCKS_N=0
prove_worker() {
    PROOF=refused PROOF_WHY=""
    read_record
    if [[ "$REC" != ok ]]; then
        rx block ls -s "session:$SID" --json
        if [[ "$REC" == none ]]; then
            # No record: nothing will be closed either way. If the handle's
            # block no longer exists (session gone, or its block closed by an
            # earlier kill while another client's block keeps the session), the
            # worker is already gone — exit 0 keeps kill idempotent.
            if [[ $RX_RC -eq 3 ]]; then PROOF=gone; return 0; fi
            if [[ $RX_RC -eq 0 ]] && ! grep -q "\"block:$BID\"" <<<"$RX_OUT"; then PROOF=gone; return 0; fi
        fi
        PROOF_WHY="$REC_WHY"; return 0
    fi
    rx block ls -s "session:$SID" --json
    if [[ $RX_RC -eq 3 ]]; then PROOF=gone; return 0; fi
    [[ $RX_RC -eq 0 ]] || rx_fail "block ls (session:$SID)"
    local shape
    shape="$(python3 -c '
import json, sys
ids = [b.get("block_id") for b in (json.load(sys.stdin).get("blocks") or []) if isinstance(b, dict)]
print("member" if sys.argv[1] in ids else "absent", len(ids))
' "block:$BID" <<<"$RX_OUT")" || { echo "error: rex block ls: unreadable response: ${RX_OUT:0:300}" >&2; exit 1; }
    BLOCKS_N="${shape#* }"
    if [[ "${shape% *}" != member ]]; then PROOF=blockgone; return 0; fi
    locate
    if [[ "$PRESENT" != true && -z "$OTHER_NOTE" ]]; then PROOF=blockgone; return 0; fi
    if [[ -n "$OTHER_NOTE" ]]; then PROOF_WHY="$OTHER_NOTE"; return 0; fi
    if [[ "$EXITED" == true ]]; then PROOF=ok; return 0; fi
    if [[ "$HPID" == 0 ]]; then
        PROOF_WHY="the handle records no agent pid (0) and block:$BID is running pid ${CHILD_PID:-?} — it cannot be proven to be the spawned agent"; return 0
    fi
    PROOF=ok   # locate matched the running pid to the handle's
}

# ── block kind and bounded retry (LYS-794) ──
# The ONE place the retry list lives: the transient CLASS TOKENS. Only
# drivers/rex-status.sh's StopFailure record can carry one: state=error,
# app=claude-code, msg STARTING with `class=<token> ` (or exactly
# `class=<token>`). The hook decides the token from the event's structured
# error fields, never from the assistant's text (its header lists the rules;
# `other` = never retried). A message without the prefix — an older hook, Pi's
# own reports, codex — is `unknown no-class`: nothing is guessed from text.
REX_RETRY_TRANSIENT_CLASSES="rate-limit overloaded unavailable network"
# The fixed turn `retry` sends — the only text it ever types. Never caller
# text, never worker text; one line, so no bracketed-paste question arises.
REX_RETRY_TURN="Continue from where you stopped."

# classify_records — read program_status JSON from RX_OUT and print
# `<kind> <reason> <fingerprint>` (fingerprint: sha256 of the root record,
# or `-`). Pure on its input; the rules are in classify_block's comment.
classify_records() {
    python3 -c '
import hashlib, json, re, sys
transient = sys.argv[1].split()
def out(kind, reason, fp="-"):
    print(kind, reason, fp); sys.exit(0)
def st(r):
    return re.sub(r"[^a-z]", "", str(r.get("state") or "").lower())[:16]
try:
    recs = json.load(sys.stdin).get("records")
except Exception:
    recs = None
if not isinstance(recs, list):
    out("unknown", "unreadable")
recs = [r for r in recs if isinstance(r, dict)]
# Any record waiting on a human — root or child, latest or not — decides.
for r in recs:
    k = str(r.get("kind") or "")
    if st(r) == "blocked" or k in ("permission", "question"):
        out("human", k if k in ("permission", "question") else "dialog")
if any(str(r.get("kind") or "") == "auth" for r in recs):
    out("unknown", "auth")
roots = [r for r in recs if not r.get("id")]
if len(roots) > 1:
    out("unknown", "ambiguous")
if len(roots) != 1 or st(roots[0]) != "error":
    out("unknown", "unmatched")
root = roots[0]
fp = hashlib.sha256(json.dumps(root, sort_keys=True).encode()).hexdigest()[:16]
msg = root.get("msg")
if root.get("app") != "claude-code" or not isinstance(msg, str):
    out("unknown", "no-class", fp)
m = re.match(r"class=([a-z][a-z-]{0,15})(?: |$)", msg)
if not m:
    out("unknown", "no-class", fp)
tok = m.group(1)
if tok in transient:
    out("transient", tok, fp)
out("unknown", "other" if tok == "other" else "unknown-class", fp)
' "$REX_RETRY_TRANSIENT_CLASSES" <<<"$RX_OUT" 2>/dev/null
}

# classify_block — the block kind of the handle's worker, read-only. Sets
# BI_KIND (human | transient | unknown | none), BI_REASON (a fixed token) and
# BI_FP (the root record's fingerprint, for retry's last check):
#   none      not blocked: reason working | done | dead
#   human     ANY record that is blocked or of kind permission / question:
#             permission | question | dialog; the folder-trust dialog on
#             screen: folder-trust (also when no hook has reported yet, so
#             `state` says working)
#   transient the one root record is the hook's StopFailure record (error,
#             app claude-code) whose msg starts with a transient class token,
#             nothing waits on a human, and the screen shows no trust dialog
#   unknown   any other blocked worker: other (the hook's never-retry class),
#             no-class (no token: older hook, Pi, codex), unknown-class, auth,
#             ambiguous, unmatched, unreadable, screen-unreadable
# Exits 1 (like state) when rex fails.
BI_KIND="" BI_REASON="" BI_FP=""
classify_block() {
    local st out
    BI_KIND=none BI_REASON=dead BI_FP=-
    locate
    [[ "$PRESENT" == true && "$EXITED" != true ]] || return 0
    read_status
    [[ "$STATUS_GONE" != true ]] || return 0
    st="$(rex_map_state true false "$ROOT_STATE" "$OTHER_STATES")"
    if [[ "$STATUS_AVAILABLE" != true ]]; then
        out="none working -"
    elif [[ "$st" == blocked ]]; then
        out="$(classify_records)" || out="unknown unreadable -"
    else
        out="none $st -"
    fi
    [[ "$out" =~ ^(human|transient|unknown|none)\ [a-z][a-z0-9-]{0,31}\ (-|[0-9a-f]{16})$ ]] || out="unknown unreadable -"
    read -r BI_KIND BI_REASON BI_FP <<<"$out"
    # Claude's folder-trust dialog comes before any hook can report, so it is
    # read from the screen: it makes the worker `human` whatever the records
    # say. A transient candidate whose screen cannot be read is not retried.
    if [[ "$BI_KIND" == transient || "$BI_REASON" == working ]]; then
        rx capture -s "session:$SID" -b "block:$BID" --trim --unwrap
        if [[ $RX_RC -ne 0 ]]; then
            [[ "$BI_KIND" == transient ]] && { BI_KIND=unknown BI_REASON=screen-unreadable; }
        elif grep -qiE 'trust (the files in )?this folder|Do you trust the files|Is this a project you created or one you trust' <<<"$RX_OUT"; then
            BI_KIND=human BI_REASON=folder-trust
        fi
    fi
    return 0
}

# retry_refuse WHY — the one REFUSED: line of `retry`, naming kind and token.
retry_refuse() {
    echo "REFUSED: rex retry rex:$HID: kind=$BI_KIND reason=$BI_REASON — $1. Nothing was sent." >&2
    exit 1
}

no_status_note() {
    echo "note: $SERVER_DESC has no program_status method (the lowest API revision known to have it is ${REX_MIN_STATUS_API_REVISION}); state can only say working or dead. Restart the Rex server onto the current build (computers.md)." >&2
}

case "$OP" in
state)
    locate
    if [[ "$PRESENT" != true || "$EXITED" == true ]]; then
        [[ -n "$OTHER_NOTE" ]] && echo "warn: $OTHER_NOTE" >&2
        rex_map_state "$PRESENT" "$EXITED" "" ""
        exit 0
    fi
    read_status
    if [[ "$STATUS_GONE" == true ]]; then
        rex_map_state false false "" ""; exit 0
    fi
    [[ "$STATUS_AVAILABLE" == true ]] || no_status_note
    [[ -n "$STATUS_NOTE" ]] && echo "note: rex status $STATUS_NOTE" >&2
    rex_map_state true false "$ROOT_STATE" "$OTHER_STATES"
    exit 0
    ;;
output)
    locate
    if [[ "$PRESENT" != true ]]; then
        [[ -n "$OTHER_NOTE" ]] && echo "warn: $OTHER_NOTE" >&2
        echo "error: no such rex worker: rex:$HID (session or block gone on $SERVER_DESC)" >&2
        exit 1
    fi
    LINES_N="${FLEET_REX_OUTPUT_LINES:-1000}"
    [[ "$LINES_N" =~ ^[0-9]{1,9}$ ]] || { echo "error: FLEET_REX_OUTPUT_LINES must be a number of at most 9 digits (0 = all), got '$LINES_N'" >&2; exit "$FLEET_EXIT_USAGE"; }
    LINES_N=$((10#$LINES_N))   # 08 is eight, not an octal error (FOLLOWUP-3 #3)
    rx capture -s "session:$SID" -b "block:$BID" --trim --unwrap
    [[ $RX_RC -eq 0 ]] || rx_fail "capture (session:$SID block:$BID)"
    if [[ "$LINES_N" == 0 ]]; then
        echo "# rex:$HID (all lines, trimmed + unwrapped)"
        printf '%s\n' "$RX_OUT"
    else
        echo "# rex:$HID (last $LINES_N lines, trimmed + unwrapped)"
        printf '%s\n' "$RX_OUT" | tail -n "$LINES_N"
    fi
    [[ "$EXITED" == true ]] && echo "# program exited: $EXIT_JSON"
    exit 0
    ;;
prompt)
    TEXT_FILE="$(mktemp "${TMPDIR:-/tmp}/rex-prompt.XXXXXX")"
    REQ_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rex-prompt-req.XXXXXX")"
    trap 'rm -rf "$TEXT_FILE" "$REQ_DIR"' EXIT
    if [[ "$2" == "-" ]]; then
        cat > "$TEXT_FILE"            # stdin turn (contract: `-`), never via argv
    else
        printf '%s' "$2" > "$TEXT_FILE"
    fi
    [[ -s "$TEXT_FILE" ]] || { echo "error: rex prompt: empty turn" >&2; exit 1; }
    # Provenance first: only a session this driver launched is typed into.
    read_record
    if [[ "$REC" != ok ]]; then
        echo "REFUSED: rex prompt: $REC_WHY. Nothing was sent. To type into that session, a human can use the Rex app." >&2
        exit 1
    fi
    locate
    if [[ "$PRESENT" != true || "$EXITED" == true ]]; then
        [[ -n "$OTHER_NOTE" ]] && echo "warn: $OTHER_NOTE" >&2
        echo "error: rex prompt: rex:$HID is gone (session, block or agent process no longer exists)" >&2
        exit 1
    fi
    # Second factor, as for kill: locate proved the block is in the handle's
    # session (else rex exit 3 -> gone) and that a recorded pid matches the
    # running program; a handle without a recorded pid cannot prove the
    # program is ours, so nothing is typed into it.
    if [[ "$HPID" == 0 ]]; then
        echo "REFUSED: rex prompt: the handle records no agent pid (0); block:$BID runs pid ${CHILD_PID:-?}, which cannot be proven to be the spawned agent. Nothing was sent." >&2
        exit 1
    fi
    read_status
    [[ "$STATUS_GONE" != true ]] || { echo "error: rex prompt: rex:$HID vanished" >&2; exit 1; }
    if [[ "$(rex_map_state true false "$ROOT_STATE" "$OTHER_STATES")" == blocked ]]; then
        echo "error: rex prompt: the worker reports blocked (${STATUS_NOTE:-waiting on a human}); nothing was sent. Answer it in the Rex session first." >&2
        exit 1
    fi
    # Bracketed paste must be on for a multi-line turn to arrive as one turn.
    block_call modes
    [[ $RX_RC -eq 0 ]] || rx_fail "block call modes (session:$SID block:$BID)"
    BRACKETED="$(python3 -c '
import json, sys
d = json.load(sys.stdin)
mods = d.get("modes") if isinstance(d, dict) else None
for m in mods or []:
    if isinstance(m, dict) and (m.get("name") in ("bracketed_paste", "bracketed-paste") or m.get("number") == 2004):
        print("true" if m.get("enabled") or m.get("on") or m.get("set") else "false")
        break
else:
    print("unknown")
' <<<"$RX_OUT" 2>/dev/null)" || BRACKETED=unknown
    if [[ "$BRACKETED" != true ]] && (( $(tr -cd '\n\r' < "$TEXT_FILE" | wc -c) > 0 )); then
        echo "error: rex prompt: the program in rex:$HID has bracketed paste ${BRACKETED/unknown/in an unknown state}, so each newline of this multi-line turn would submit separately. Nothing was sent." >&2
        exit 1
    fi
    # Requests: one paste event per chunk, each JSON document under Rex's 64 KiB
    # control-message cap with room for the envelope.
    NREQ="$(python3 -c '
import json, os, sys
text_file, sid, bid, out = sys.argv[1:5]
with open(text_file, encoding="utf-8", errors="replace") as fh:
    text = fh.read()
LIMIT = 48 * 1024
def req(chunk):
    return json.dumps({"session_id": sid, "block_id": bid,
                       "event": {"type": "paste", "payload": {"text": chunk}}}, ensure_ascii=False).encode()
n, i = 0, 0
while i < len(text):
    size = 16384
    while True:
        body = req(text[i:i + size])
        if len(body) <= LIMIT or size == 1:
            break
        size //= 2
    with open(os.path.join(out, "%06d.json" % n), "wb") as fh:
        fh.write(body)
    n += 1
    i += size
print(n)
' "$TEXT_FILE" "session:$SID" "block:$BID" "$REQ_DIR")" || { echo "error: rex prompt: could not encode the turn" >&2; exit 1; }
    SENT=0
    for req in "$REQ_DIR"/*.json; do
        rx_in "$req" api call block.event -
        if [[ $RX_RC -ne 0 ]]; then
            echo "error: rex prompt: paste $((SENT + 1)) of $NREQ failed (exit $RX_RC): ${RX_ERR:-$RX_OUT}" >&2
            [[ $SENT -gt 0 ]] && echo "  $SENT chunk(s) were already pasted into the input box and NOT submitted; clear it in the Rex session (ctrl+c in claude) before retrying." >&2
            exit 1
        fi
        SENT=$((SENT + 1))
    done
    rx send-key -s "session:$SID" -b "block:$BID" enter
    if [[ $RX_RC -ne 0 ]]; then
        echo "error: rex prompt: the turn was pasted but Enter failed (exit $RX_RC): $RX_ERR — press Enter in the Rex session" >&2
        exit 1
    fi
    exit 0
    ;;
blockinfo)
    classify_block
    echo "kind=$BI_KIND reason=$BI_REASON"
    exit 0
    ;;
retry)
    # Read-only first: the kind, provenance (the launch record, as for
    # prompt) and the pid second factor. `--check` stops there (bin/fleet-ctl.sh
    # runs it before counting the retry in the ledger); without it this
    # classification IS the re-read immediately before sending.
    classify_block
    read_record
    [[ "$REC" == ok ]] || retry_refuse "not launched by this driver: $REC_WHY"
    [[ "$HPID" != 0 ]] || retry_refuse "the handle records no agent pid (0), so the program cannot be proven to be the spawned agent"
    case "$BI_KIND" in
        transient) ;;
        human)   retry_refuse "the worker waits on a human (a prompt, question or dialog); answer it in the Rex session" ;;
        unknown) retry_refuse "only a transient provider error is retried; report this block to Zach" ;;
        *)       retry_refuse "the worker is not blocked" ;;
    esac
    if [[ "${2:-}" == "--check" ]]; then
        echo "kind=$BI_KIND reason=$BI_REASON"
        exit 0
    fi
    REQ_FILE="$(mktemp "${TMPDIR:-/tmp}/rex-retry.XXXXXX")" || { echo "error: rex retry: mktemp failed; nothing was sent" >&2; exit 1; }
    trap 'rm -f "$REQ_FILE"' EXIT
    python3 -c '
import json, sys
sys.stdout.write(json.dumps({"session_id": sys.argv[1], "block_id": sys.argv[2],
                             "event": {"type": "paste", "payload": {"text": sys.argv[3]}}}))
' "session:$SID" "block:$BID" "$REX_RETRY_TURN" > "$REQ_FILE" || { echo "error: rex retry: could not encode the turn; nothing was sent" >&2; exit 1; }
    PRE_FP="$BI_FP" PRE_REASON="$BI_REASON"
    # The last check, the last thing before the paste: program_status must
    # still give the SAME transient record (same fingerprint: id, state, app,
    # msg and class) and no record waiting on a human. After it, paste and
    # Enter go back to back with nothing that can refuse in between, so a
    # refused retry never leaves text in the worker's input.
    block_call program_status
    LAST="unread"
    if [[ $RX_RC -eq 0 ]]; then LAST="$(classify_records)" || LAST="unreadable"; fi
    if [[ "$LAST" != "transient $PRE_REASON $PRE_FP" ]]; then
        echo "error: rex retry: the worker's status changed at the last check (now: ${LAST%% *}); nothing was sent." >&2
        exit 1
    fi
    rx_in "$REQ_FILE" api call block.event -
    if [[ $RX_RC -ne 0 ]]; then
        echo "error: rex retry: the paste failed (exit $RX_RC): ${RX_ERR:-$RX_OUT}; Enter was not sent." >&2
        exit 1
    fi
    rx send-key -s "session:$SID" -b "block:$BID" enter
    if [[ $RX_RC -ne 0 ]]; then
        echo "error: rex retry: the turn was pasted but Enter failed (exit $RX_RC): $RX_ERR — press Enter in the Rex session" >&2
        exit 1
    fi
    # Read once more right after the key: a prompt that appeared during the
    # retry may have taken the Enter.
    classify_block
    if [[ "$BI_KIND" == human ]]; then
        echo "WARNING: rex retry: a prompt appeared during the retry (kind=human reason=$BI_REASON) — the Enter may have answered it. Check the Rex session now." >&2
        exit 1
    fi
    BI_REASON="$PRE_REASON"
    echo "rex retry: sent the fixed turn to rex:$HID (reason $BI_REASON)"
    exit 0
    ;;
kill)
    # Rex ids are never reused (Rex docs, "The CLI": "an ID that never changes
    # and is never reused"), so the pane-id-reuse race documented in
    # drivers/herdr.sh cannot happen here. Ownership comes from the launch
    # record (prove_worker); a refused handle exits 1 — not 4, which the
    # contract reserves for "invoked outside a sanctioned entry point".
    #
    # The worker's BLOCK is closed by id, never the session wholesale: `rex
    # kill session:<id>` would also end any block another client added between
    # our check and the kill, and no check ordering prevents that. Closing a
    # block ends only that block (verified live: a split sibling kept running).
    # Rex keeps a session whose last block closed, so an EMPTIED session is
    # then removed with `rex kill`. Residual race, accepted: a client adding a
    # block to that already-empty fleet session in the instant between our
    # `block ls` (0 blocks) and the kill loses it — the session holds no
    # worker any more, and session.destroy has no only-if-empty form.
    manual="rex --autostart=false${SERVER:+ -S $SERVER} block close -s session:$SID block:$BID"
    prove_worker
    case "$PROOF" in
        gone)
            remove_record
            echo "note: rex:$HID already gone — nothing to stop" >&2
            exit 0 ;;
        refused)
            echo "REFUSED: rex kill: $PROOF_WHY. Nothing was closed. If this really is the worker, check it in the Rex app and close it there (or: $manual)." >&2
            exit 1 ;;
        ok)
            rx block close -s "session:$SID" "block:$BID"
            [[ $RX_RC -eq 0 || $RX_RC -eq 3 ]] || rx_fail "block close block:$BID (session:$SID)" ;;
        blockgone)
            echo "note: the worker's block:$BID was already closed" >&2 ;;
    esac
    rx block ls -s "session:$SID" --json
    if [[ $RX_RC -eq 3 ]]; then
        remove_record; exit 0
    fi
    [[ $RX_RC -eq 0 ]] || rx_fail "block ls (session:$SID, after closing the worker's block)"
    LEFT="$(python3 -c '
import json, sys
ids = [b.get("block_id") for b in (json.load(sys.stdin).get("blocks") or []) if isinstance(b, dict)]
if sys.argv[1] in ids:
    print("still")
else:
    print(len(ids))
' "block:$BID" <<<"$RX_OUT")" || { echo "error: rex block ls: unreadable response" >&2; exit 1; }
    if [[ "$LEFT" == still ]]; then
        echo "error: rex kill: block:$BID is still in session:$SID after block close" >&2
        exit 1
    fi
    remove_record   # the worker is gone; the record has nothing left to authorise
    if [[ "$LEFT" == 0 ]]; then
        rx kill "session:$SID"
        if [[ $RX_RC -ne 0 && $RX_RC -ne 3 ]]; then
            echo "warn: the worker is gone, but its emptied session:$SID could not be removed (exit $RX_RC: $RX_ERR); remove it in the Rex app" >&2
        fi
    else
        echo "note: the worker's block is closed; session:$SID is kept because it still holds $LEFT block(s) this worker does not own" >&2
    fi
    exit 0
    ;;
esac

# ── spawn ────────────────────────────────────────────────────────────────────
fleet_parse_spawn_args "$@"
CLIENT="$SPAWN_CLIENT" SLUG="$SPAWN_SLUG" TIER="$SPAWN_TIER" SPEC="$SPAWN_SPEC"
REPO="$SPAWN_REPO" BRANCH="$SPAWN_BRANCH" AGENT="$SPAWN_AGENT" MODEL="$SPAWN_MODEL"
PERM_MODE="${FLEET_REX_PERMISSION_MODE:-auto}"

# dispatch.sh derives the branch from client/slug; refuse rather than report a
# branch it did not create (same rule as drivers/cmux.sh and drivers/herdr.sh).
if [[ "$BRANCH" != "agent/${CLIENT}-${SLUG}" ]]; then
    echo "error: rex driver only supports branch agent/${CLIENT}-${SLUG} (dispatch.sh derives it); got $BRANCH" >&2
    exit "$FLEET_EXIT_USAGE"
fi
[[ "$MODEL" =~ ^[A-Za-z0-9._:/-]+$ ]] || { echo "error: model '$MODEL' has unexpected characters" >&2; exit "$FLEET_EXIT_USAGE"; }
case "$AGENT" in
    claudeAgent)
        KIND=claude
        # `default` is claude's hidden alias of `manual` (still accepted by
        # claude 2.1.325, which lists manual).
        case "$PERM_MODE" in
            auto|default|manual|acceptEdits|plan|dontAsk|bypassPermissions) ;;
            *) echo "error: FLEET_REX_PERMISSION_MODE '$PERM_MODE' is not a claude permission mode" >&2; exit "$FLEET_EXIT_USAGE" ;;
        esac
        PERM_ARGS=(--permission-mode "$PERM_MODE")
        ;;
    codex)
        KIND=codex
        # Same meanings as drivers/herdr.sh: `auto` = sandboxed workspace
        # writes, asking before anything outside them. No codex was launched
        # in LYS-725 (spec rule); see SUMMARY.
        case "$PERM_MODE" in
            auto)    PERM_ARGS=(--sandbox workspace-write --ask-for-approval on-request) ;;
            default) PERM_ARGS=() ;;
            *) echo "error: FLEET_REX_PERMISSION_MODE '$PERM_MODE' has no codex equivalent (auto|default)" >&2; exit "$FLEET_EXIT_USAGE" ;;
        esac
        ;;
    pi)
        KIND=pi
        # LYS-771: the route reaches a Pi worker as arguments of
        # bin/pi-worker.sh, so it must be complete and consistent here, before
        # anything exists. A key item name is never echoed (a misplaced key
        # value must not reach a log).
        pi_refuse() { echo "error: rex driver: --agent pi refused: $1. Nothing was created." >&2; exit "$FLEET_EXIT_USAGE"; }
        R_HARNESS="${FLEET_ROUTE_HARNESS:-}" R_PROVIDER="${FLEET_ROUTE_PROVIDER:-}"
        R_UPSTREAM="${FLEET_ROUTE_UPSTREAM:-}" R_KEY="${FLEET_ROUTE_KEY:-}" R_CLASS="${FLEET_DATA_CLASS:-}"
        [[ "$R_HARNESS" == pi ]] || pi_refuse "FLEET_ROUTE_HARNESS is '${R_HARNESS}', not pi"
        case "$R_PROVIDER" in
            openrouter)
                [[ "$R_UPSTREAM" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || pi_refuse "provider openrouter needs FLEET_ROUTE_UPSTREAM = an OpenRouter provider slug, got '${R_UPSTREAM}'"
                case "$R_KEY" in
                    fleet-openrouter-internal|fleet-openrouter-confidential) ;;
                    *) pi_refuse "provider openrouter needs FLEET_ROUTE_KEY = fleet-openrouter-internal or fleet-openrouter-confidential (value not shown)" ;;
                esac ;;
            lmstudio)
                [[ "$R_UPSTREAM" == - ]] || pi_refuse "provider lmstudio needs FLEET_ROUTE_UPSTREAM=-, got '${R_UPSTREAM}'"
                [[ "$R_KEY" == - ]] || pi_refuse "provider lmstudio needs FLEET_ROUTE_KEY=- (value not shown)" ;;
            *) pi_refuse "FLEET_ROUTE_PROVIDER is '${R_PROVIDER}', not a pi provider (openrouter, lmstudio)" ;;
        esac
        case "$R_CLASS" in
            internal|client-confidential|restricted) ;;
            *) pi_refuse "FLEET_DATA_CLASS is '${R_CLASS}', not internal, client-confidential or restricted" ;;
        esac
        [[ "$PERM_MODE" == auto ]] || pi_refuse "FLEET_REX_PERMISSION_MODE '$PERM_MODE': Pi has no permission modes (only auto, the worker profile's setting)"
        [[ "$CLIENT" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && "$SLUG" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
            || pi_refuse "client and slug must match [A-Za-z0-9][A-Za-z0-9._-]* (no /, no leading dot: they are the two levels <client>/<slug> of the worker's Pi agent dir)"
        PERM_ARGS=()
        PI_WORKER="$KIT_ROOT/bin/pi-worker.sh"
        [[ -x "$PI_WORKER" ]] || { echo "error: rex driver: $PI_WORKER missing or not executable. Nothing was created." >&2; exit 1; }
        ;;
    *)
        echo "error: rex driver: unknown --agent '$AGENT' (claudeAgent -> claude, codex -> codex, pi -> bin/pi-worker.sh)" >&2
        exit "$FLEET_EXIT_USAGE"
        ;;
esac
[[ -f "$SPEC" ]] || { echo "error: spec not found: $SPEC" >&2; exit 1; }
# Numeric settings are validated here, before any rex call or worktree, and
# read as base 10: a leading zero (08) must never become a bash octal error
# after the session and its record exist (FOLLOWUP-3 #3).
CONFIRM_SECS="${FLEET_REX_CONFIRM_SECS:-20}"
if [[ ! "$CONFIRM_SECS" =~ ^[0-9]{1,4}$ ]]; then
    echo "error: FLEET_REX_CONFIRM_SECS must be a whole number of seconds (at most 4 digits), got '$CONFIRM_SECS'. Nothing was created." >&2
    exit "$FLEET_EXIT_USAGE"
fi
CONFIRM_SECS=$((10#$CONFIRM_SECS))
HOOK_SCRIPT="$KIT_ROOT/drivers/rex-status.sh"
HOOK_SETTINGS="$KIT_ROOT/drivers/rex-claude-settings.json"
if [[ "$KIND" == claude ]]; then
    [[ -x "$HOOK_SCRIPT" && -f "$HOOK_SETTINGS" ]] \
        || { echo "error: rex driver: status hooks missing ($HOOK_SCRIPT executable, $HOOK_SETTINGS)" >&2; exit 1; }
fi
LABEL="$(rex_session_label "$CLIENT" "$SLUG")"

# ── preflight (nothing created yet) ──
# Server reachable? (rex exit 4 = no server; the fix is opening Rex.)
rx api call server.version
if [[ $RX_RC -ne 0 ]]; then
    [[ $RX_RC -eq 4 ]] && rx_fail "server.version"
    rx whoami --json           # older servers: whoami carries the same fields
    [[ $RX_RC -eq 0 ]] || rx_fail "server.version / whoami"
fi
SV="$(jfields rex_version api_revision <<<"$RX_OUT" 2>/dev/null)" || SV=""
SERVER_VERSION="$(sed -n 1p <<<"$SV")"; SERVER_API="$(sed -n 2p <<<"$SV")"
CV="$("$REX_BIN" version --json 2>/dev/null | jfields rex_version api_revision 2>/dev/null)" || CV=""
CLI_VERSION="$(sed -n 1p <<<"$CV")"
rx api list --json
API_FP="" HAS_STATUS=false
if [[ $RX_RC -eq 0 ]]; then
    API_FP="$(rex_api_fingerprint <<<"$RX_OUT" 2>/dev/null)" || API_FP=""
    grep -q '"com.superlogical.terminal.program_status"' <<<"$RX_OUT" && HAS_STATUS=true
fi
# Compatibility (LYS-727): the API fingerprint and program_status are the
# alarm — warn loudly, never refuse (bin/t3-bump.sh check is the hard
# signal). The CLI / server VERSION is information only: Rex Beta updates
# itself about daily, so a version that differs from drivers/rex.env says
# nothing on its own and prints nothing here. A server older than its CLI
# gets one quiet note (a restart picks up the update).
if [[ -n "$SERVER_VERSION" && -n "$CLI_VERSION" ]] && [[ "$(rex_vcmp "$SERVER_VERSION" "$CLI_VERSION")" == "-1" ]]; then
    echo "note: $SERVER_DESC runs rex ${SERVER_VERSION}, older than the CLI rex ${CLI_VERSION} — restart Rex from the app (Settings > Server, or quit and reopen; ends running sessions) between dispatches to pick up the update." >&2
fi
if [[ "$HAS_STATUS" != true ]]; then
    {
        echo "WARNING: REX SERVER HAS NO program_status — $SERVER_DESC (rex ${SERVER_VERSION:-unknown}, API revision ${SERVER_API:-unknown})"
        echo "  does not offer OSC 7501 status records (lowest API revision known to have them: ${REX_MIN_STATUS_API_REVISION}). This worker's state will read only"
        echo "  working or dead — never blocked or done. Restart the Rex server onto the current build. Continuing."
    } >&2
fi
if [[ -n "$API_FP" && "$API_FP" != "$REX_API_SHA256" ]]; then
    {
        echo "WARNING: REX API DRIFT — the schemas of the server methods this driver calls on $SERVER_DESC (sha256 ${API_FP:0:12}…) differ from"
        echo "  drivers/rex.env (${REX_API_SHA256:0:12}…, last verified with rex ${REX_VERIFIED_VERSION}). A method was removed or its inputs changed;"
        echo "  this launch may misbehave. Run bin/t3-bump.sh check, review drivers/rex.sh against the new schemas, then bin/t3-bump.sh rex-refresh. Continuing."
    } >&2
fi

# One session per task: a live session already carrying this label is almost
# certainly this task's worker. Refuse before anything is cut.
rx ls --json
[[ $RX_RC -eq 0 ]] || rx_fail "ls"
TAKEN="$(python3 -c '
import json, sys
for s in json.load(sys.stdin).get("sessions") or []:
    if s.get("label") == sys.argv[1]:
        print(s.get("session_id") or "?")
        break
' "$LABEL" <<<"$RX_OUT")" || TAKEN=""
if [[ -n "$TAKEN" ]]; then
    echo "LAUNCH REFUSED: $SERVER_DESC already has a session labelled '$LABEL' ($TAKEN). Nothing was created. Kill that worker first (bin/fleet-ctl.sh kill <its handle>), or use another task slug." >&2
    exit 1
fi

# Launch records must be writable before anything is created (see header).
if ! ensure_state_dir; then
    echo "error: rex driver: launch record directory unusable: $REC_WHY (FLEET_REX_STATE_DIR). Nothing was created." >&2
    exit 1
fi

# ── worktree ──
DISPATCH_ERR="$(mktemp "${TMPDIR:-/tmp}/rex-dispatch.XXXXXX")"
trap 'rm -f "$DISPATCH_ERR"' EXIT
BRANCH_BEFORE=0
git -C "$REPO" show-ref --verify --quiet "refs/heads/$BRANCH" && BRANCH_BEFORE=1
set +e
WT_PATH="$("$KIT_ROOT/bin/dispatch.sh" "$REPO" "$CLIENT" "$SLUG" 2>"$DISPATCH_ERR")"
RC=$?
set -e
cat "$DISPATCH_ERR" >&2
if [[ $RC -ne 0 || -z "$WT_PATH" ]]; then
    if [[ $BRANCH_BEFORE -eq 0 ]] && git -C "$REPO" show-ref --verify --quiet "refs/heads/$BRANCH"; then
        # dispatch.sh failed AFTER `git worktree add` (e.g. its `mkdir -p
        # .agent` hit a dangling .agent symlink from the base commit).
        echo "LAUNCH FAILED: bin/dispatch.sh exited $RC after creating branch $BRANCH — its worktree probably exists too (git -C $REPO worktree list; bin/closeout.sh removes it). No Rex session, no agent." >&2
    else
        echo "LAUNCH FAILED: bin/dispatch.sh exited $RC — no worktree, no Rex session, no agent." >&2
    fi
    exit 1
fi
BASE_LINE="$(sed -n 's/^base: //p' "$DISPATCH_ERR" | tail -1)"

HANDLE="" SID="" BID="" AGENT_NOTE="" REC_WRITTEN=0
# spawn_fail WHAT — after the worktree exists: say exactly what exists and
# what does not, keep whatever handle exists on stdout, exit 1.
spawn_fail() {
    [[ -n "$HANDLE" ]] && echo "handle: $HANDLE"
    echo "worktree: $WT_PATH"
    echo "branch: $BRANCH"
    {
        echo "LAUNCH FAILED: $1"
        echo "  exists:  worktree $WT_PATH on branch $BRANCH (bin/closeout.sh removes it)"
        if [[ -n "$SID" ]]; then
            echo "  exists:  Rex session session:$SID labelled '$LABEL' on $SERVER_DESC (kept open so its screen can be read)"
            echo "  agent:   ${AGENT_NOTE:-not confirmed}"
            if [[ -n "$HANDLE" && $REC_WRITTEN -eq 1 && ( "$HPID" != 0 || -n "${EXIT_INFO:-}" ) ]]; then
                echo "  Remove it with: bin/fleet-ctl.sh kill $HANDLE   (worktree stays)"
            else
                # fleet-ctl kill refuses without a launch record, and a pid-less
                # handle while something runs (prove_worker).
                echo "  Remove it: check session:$SID in the Rex app and close it there, or"
                echo "  rex --autostart=false${SERVER:+ -S $SERVER} kill session:$SID   (worktree stays)"
            fi
        else
            echo "  missing: Rex session and agent (never created)"
        fi
    } >&2
    exit 1
}

# The worktree's content comes from the repo's base commit, so `.agent` or
# `.agent/SPEC.md` may be a committed symlink; writing through it could
# overwrite a file outside this worktree (another task's spec). Refuse
# symlinks and non-directories; replace a regular SPEC.md via temp + rename
# inside .agent/ (rename replaces the entry, never follows it).
AGENT_DIR="$WT_PATH/.agent"
if [[ -L "$AGENT_DIR" ]]; then
    spawn_fail "$AGENT_DIR is a symlink (committed in the repo's base) — refusing to write the spec through it; nothing was written"
elif [[ -e "$AGENT_DIR" && ! -d "$AGENT_DIR" ]]; then
    spawn_fail "$AGENT_DIR exists and is not a directory — refusing to write the spec"
fi
[[ -d "$AGENT_DIR" ]] || mkdir "$AGENT_DIR" || spawn_fail "could not create $AGENT_DIR"
if [[ -L "$AGENT_DIR/SPEC.md" ]]; then
    spawn_fail "$AGENT_DIR/SPEC.md is a symlink (committed in the repo's base) — refusing to write the spec through it; nothing was written"
elif [[ -e "$AGENT_DIR/SPEC.md" && ! -f "$AGENT_DIR/SPEC.md" ]]; then
    spawn_fail "$AGENT_DIR/SPEC.md exists and is not a regular file — refusing to write the spec"
fi
SPEC_TMP="$(mktemp "$AGENT_DIR/.SPEC.md.XXXXXX")" || spawn_fail "could not create a temp file in $AGENT_DIR"
if ! cp "$SPEC" "$SPEC_TMP" || ! mv -f "$SPEC_TMP" "$AGENT_DIR/SPEC.md"; then
    rm -f "$SPEC_TMP"
    spawn_fail "could not write the spec to $AGENT_DIR/SPEC.md"
fi

# ── the agent's command line ──
PREAMBLE="You are the fleet worker for ${CLIENT}/${SLUG} (tier ${TIER}) on branch ${BRANCH}, in the worktree ${WT_PATH}. .agent/SPEC.md is your spec: read all of it now and follow it to the end. This terminal is the Rex session '${LABEL}', named by the fleet: do not rename this Rex session, even if a hook or skill tells you to."
if [[ "$KIND" == claude ]]; then
    AGENT_ARGV=(claude --model "$MODEL" "${PERM_ARGS[@]}" --settings "$HOOK_SETTINGS" "$PREAMBLE")
elif [[ "$KIND" == pi ]]; then
    # The route as arguments; none is a secret (R_KEY is an item NAME).
    AGENT_ARGV=("$PI_WORKER" --client "$CLIENT" --slug "$SLUG" --worktree "$WT_PATH"
                --provider "$R_PROVIDER" --model "$MODEL" --upstream "$R_UPSTREAM" --key "$R_KEY"
                -- "$PREAMBLE")
else
    AGENT_ARGV=(codex --model "$MODEL" "${PERM_ARGS[@]+"${PERM_ARGS[@]}"}" "$PREAMBLE")
fi
# Launch wrapper, run by Rex in the new terminal (argv exec'd, not typed):
#  - drop orchestrator-context variables in case the Rex server itself was
#    started from such a shell (a CLI autostart inside Claude Code / cmux);
#  - FLEET_REX_HOOK tells the status hooks where the hook script is;
#  - CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1 turns off Claude Code's OWN OSC 7501
#    writer. Claude Code 2.1.325 probes the terminal (`OSC 7501 ; ?`) and, in
#    Rex, reports working / blocked / done itself (found live, LYS-725 SUMMARY).
#    Two writers on one root record race: its writer caches the last value it
#    sent and never repeats it, so after a hook report it may not correct the
#    record, and its `done` (no msg) replaced the hook's `done` 50 ms later.
#    The hooks are the single writer because their behaviour is pinned in this
#    repo and tested. The variable also stops Claude from setting the tab
#    title, which Rex does not need (the session label names the worker).
#  - FLEET_REX_TTY = this terminal's pty path, for the hooks (they run with no
#    controlling terminal);
#  - exec, so the agent keeps the pid Rex reports for the block;
#  - the worker credential block (fleet_worker_cred_env, LYS-786): no
#    SSH_AUTH_SOCK / GitHub token / askpass, GIT_TERMINAL_PROMPT=0, no git
#    credential helper, every push rewritten to a helper that does not exist,
#    GH_CONFIG_DIR an empty 0700 directory. It stops a worker that pushes
#    because its model decided to, not one that goes looking for credentials.
#    The GH_CONFIG_DIR lives in the worktree's git admin dir, so
#    `git worktree remove` (bin/closeout.sh) deletes it with the worktree.
WT_ADMIN_DIR="$(git -C "$WT_PATH" rev-parse --absolute-git-dir 2>/dev/null)" || WT_ADMIN_DIR=""
WORKER_GH_DIR="$(fleet_worker_gh_dir "${WT_ADMIN_DIR:-/nonexistent}/fleet-gh-config")" \
    || spawn_fail "could not create an empty private GH_CONFIG_DIR for the worker in the worktree's git dir '${WT_ADMIN_DIR:-?}'"
fleet_worker_cred_env "$WORKER_GH_DIR"
LAUNCH=(/usr/bin/env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u CLAUDE_CODE_SSE_PORT
        -u CMUX_WORKSPACE_ID -u CMUX_SURFACE_ID -u CMUX_SOCKET_PATH -u T3CODE_THREADS_TOKEN
        -u FLEET_DRIVER_CALLER -u FLEET_BACKEND -u FLEET_REX_TTY "${FLEET_WORKER_ENV_UNSET[@]}"
        "FLEET_REX_HOOK=$HOOK_SCRIPT" CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1 "${FLEET_WORKER_ENV_SET[@]}"
        /bin/sh -c 'FLEET_REX_TTY="$(tty 2>/dev/null)" || FLEET_REX_TTY=; export FLEET_REX_TTY; exec "$@"'
        fleet-rex-worker "${AGENT_ARGV[@]}")
# A Pi worker gets the same orchestrator-context drops and credential block, plus every variable
# that can make the bash running pi-worker.sh trace or run code before its
# first line (BASH_ENV, ENV, SHELLOPTS, BASHOPTS, PS4, BASH_XTRACEFD;
# FOLLOWUP-1 B) — no claude hooks, no tty wrapper. bin/pi-worker.sh scrubs the
# rest (PI_*, CMUX_*, provider keys) and execs pi, which keeps the pid.
if [[ "$KIND" == pi ]]; then
    LAUNCH=(/usr/bin/env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u CLAUDE_CODE_SSE_PORT
            -u CMUX_WORKSPACE_ID -u CMUX_SURFACE_ID -u CMUX_SOCKET_PATH -u T3CODE_THREADS_TOKEN
            -u FLEET_DRIVER_CALLER -u FLEET_BACKEND -u FLEET_REX_TTY
            -u BASH_ENV -u ENV -u SHELLOPTS -u BASHOPTS -u PS4 -u BASH_XTRACEFD
            "${FLEET_WORKER_ENV_UNSET[@]}" "${FLEET_WORKER_ENV_SET[@]}"
            "${AGENT_ARGV[@]}")
fi

# ── Rex session ──
rx new "$LABEL" -c "$WT_PATH" --keep-open --json -- "${LAUNCH[@]}"
if [[ $RX_RC -ne 0 ]]; then
    spawn_fail "rex new failed (exit $RX_RC) on $SERVER_DESC: ${RX_ERR:-$RX_OUT}"
fi
N="$(jfields session_id initial_windows <<<"$RX_OUT" 2>/dev/null)" || N=""
SID_FULL="$(sed -n 1p <<<"$N")"
BID_FULL="$(python3 -c '
import json, sys
w = json.loads(sys.argv[1] or "[]")
print(((w[0].get("block_ids") or [""])[0]) if w else "")
' "$(sed -n 2p <<<"$N")" 2>/dev/null)" || BID_FULL=""
SID="${SID_FULL#session:}" BID="${BID_FULL#block:}"
if [[ ! "$SID" =~ $UUID_RE ]]; then
    SID=""
    spawn_fail "rex new returned no usable session id: ${RX_OUT:0:300} — a session labelled '$LABEL' may exist anyway (rex ls)"
fi
if [[ ! "$BID" =~ $UUID_RE ]]; then
    BID=""
    spawn_fail "rex new returned no usable block id for session:$SID: ${RX_OUT:0:300}"
fi
SRV_SUFFIX=""
[[ -n "$SERVER" ]] && SRV_SUFFIX="@$SERVER"
HPID=0
HANDLE="rex:${SID}/${BID}/0${SRV_SUFFIX}"
if ! write_record; then
    AGENT_NOTE="started, but fleet-ctl cannot manage it without its record"
    spawn_fail "could not write the launch record $REX_STATE_DIR/$SID${REC_WHY:+ ($REC_WHY)}"
fi
REC_WRITTEN=1

# ── launch confirmation, from what Rex reports ──
# Sample the block's process every 0.5 s. Exited at any sample -> failed.
# Running: codex is confirmed after a 3 s settle; claude is watched up to
# FLEET_REX_CONFIRM_SECS for its first status record (the UserPromptSubmit
# hook fires when the preamble is submitted) or the folder-trust dialog. The
# window ending with the agent still running is a launch (exit 0), never a
# failure.
SAMPLES=$(( CONFIRM_SECS * 2 ))
(( SAMPLES < 6 )) && SAMPLES=6
START_NOTE="" BLOCKED_AT_START=0 EXIT_INFO="" READ_FAILS=0 READ_OK=0 LAST_OK=0
# trust_on_screen — Claude Code's workspace-trust dialog is up.
trust_on_screen() {
    rx capture -s "session:$SID" -b "block:$BID" --trim --unwrap
    [[ $RX_RC -eq 0 ]] && grep -qiE 'trust (the files in )?this folder|Do you trust the files|Is this a project you created or one you trust' <<<"$RX_OUT"
}
for i in $(seq 1 "$SAMPLES"); do
    sleep 0.5
    block_call process
    if [[ $RX_RC -eq 3 ]]; then
        AGENT_NOTE="the session vanished during launch (rex: ${RX_ERR})"
        SID_GONE="session:$SID"; SID=""
        spawn_fail "Rex session $SID_GONE disappeared right after creation (something killed it, or the server stopped)"
    fi
    if [[ $RX_RC -ne 0 ]]; then
        READ_FAILS=$((READ_FAILS + 1)); LAST_OK=0
        continue
    fi
    P="$(jfields last_exit child.pid child.name <<<"$RX_OUT" 2>/dev/null)" || { READ_FAILS=$((READ_FAILS + 1)); LAST_OK=0; continue; }
    EXIT_INFO="$(sed -n 1p <<<"$P")"
    CPID="$(sed -n 2p <<<"$P")"
    # A reply with neither last_exit nor a child pid observes nothing: it
    # counts as a failed read (FOLLOWUP-3 #2), so it can never confirm a
    # launch from an older pid or leave a pid-less handle.
    if [[ -z "$EXIT_INFO" && ! "$CPID" =~ ^[0-9]+$ ]]; then
        READ_FAILS=$((READ_FAILS + 1)); LAST_OK=0
        continue
    fi
    READ_OK=$((READ_OK + 1)); LAST_OK=1
    if [[ -n "$EXIT_INFO" ]]; then
        break
    fi
    if [[ "$CPID" =~ ^[0-9]+$ && "$HPID" == 0 ]]; then
        HPID="$CPID"
        HANDLE="rex:${SID}/${BID}/${HPID}${SRV_SUFFIX}"
    fi
    if [[ "$KIND" == codex ]]; then
        (( i >= 6 )) && { START_NOTE="running (pid ${HPID}); no status reporting for codex"; break; }
        continue
    fi
    if [[ "$HAS_STATUS" == true ]]; then
        block_call program_status
        SEEN=""
        [[ $RX_RC -eq 0 ]] && SEEN="$(python3 -c '
import json, sys
try:
    recs = json.load(sys.stdin).get("records") or []
except Exception:
    recs = []
states = [str(r.get("state")) for r in recs if isinstance(r, dict)]
print("blocked" if "blocked" in states else ("some" if states else ""))
' <<<"$RX_OUT" 2>/dev/null)" || SEEN=""
        if [[ -n "$SEEN" ]]; then
            if [[ "$SEEN" == blocked ]]; then
                BLOCKED_AT_START=1; START_NOTE="BLOCKED at startup — the agent reports it is waiting on a human"
            elif [[ "$KIND" == pi ]]; then
                START_NOTE="running (pid ${HPID}) and reporting status (Pi's own OSC 7501 reports)"
            else
                START_NOTE="running (pid ${HPID}) and reporting status (hooks live)"
            fi
            break
        fi
    fi
    if [[ "$KIND" == claude ]] && (( i % 2 == 0 )) && trust_on_screen; then
        BLOCKED_AT_START=1
        START_NOTE="BLOCKED at startup — Claude's folder-trust dialog is waiting on a human"
        break
    fi
done
# The LAST read decides (FOLLOWUP-2). Every early exit from the loop above
# follows a successful read, so LAST_OK=0 here means the window ended on a
# failed read: an older "running" observation is stale. Read once more; if
# that fails too, the launch is not confirmed — whether or not the agent was
# ever seen. An agent whose most recent successful read shows it running,
# with no failed read after it, is launched.
if [[ $LAST_OK -ne 1 && -z "$EXIT_INFO" ]]; then
    block_call process
    if [[ $RX_RC -eq 3 ]]; then
        AGENT_NOTE="the session vanished during launch (rex: ${RX_ERR})"
        SID_GONE="session:$SID"; SID=""
        spawn_fail "Rex session $SID_GONE disappeared during launch"
    fi
    P=""
    [[ $RX_RC -eq 0 ]] && P="$(jfields last_exit child.pid <<<"$RX_OUT" 2>/dev/null)" || P=""
    # Same rule as the window: only last_exit or a numeric child pid counts.
    if [[ -n "$(sed -n 1p <<<"$P")" || "$(sed -n 2p <<<"$P")" =~ ^[0-9]+$ ]]; then
        EXIT_INFO="$(sed -n 1p <<<"$P")"
        CPID="$(sed -n 2p <<<"$P")"
        if [[ -z "$EXIT_INFO" ]]; then
            if [[ "$HPID" == 0 ]]; then HPID="$CPID"; HANDLE="rex:${SID}/${BID}/${HPID}${SRV_SUFFIX}"; fi
            if [[ $READ_OK -eq 0 ]]; then
                START_NOTE="running (pid ${HPID}); observed only by a late read after $READ_FAILS failed reads — hooks not confirmed"
            else
                START_NOTE="running (pid ${HPID}); confirmed by a re-read after $READ_FAILS failed reads — hooks not confirmed"
            fi
        fi
        READ_OK=$((READ_OK + 1))
    else
        READ_FAILS=$((READ_FAILS + 1))
        if [[ $READ_OK -eq 0 ]]; then
            AGENT_NOTE="UNKNOWN — every process read failed or showed no process ($READ_FAILS reads, last: exit $RX_RC ${RX_ERR}); the session may still be running"
            spawn_fail "could not observe the $KIND process in Rex session session:$SID at all, so the launch is not confirmed"
        fi
        AGENT_NOTE="UNKNOWN — was running (pid ${HPID}) at the last successful read; Rex has not shown it since ($READ_FAILS failed or pid-less reads, last: exit $RX_RC ${RX_ERR})"
        spawn_fail "could not confirm the $KIND process in Rex session session:$SID is still running"
    fi
fi
if [[ -n "$EXIT_INFO" ]]; then
    AGENT_NOTE="exited during launch: last_exit $EXIT_INFO"
    rx capture -s "session:$SID" -b "block:$BID" --trim --unwrap
    {
        echo "Rex reports the agent's process exited: $EXIT_INFO"
        echo "--- screen tail (rex capture) ---"
        printf '%s\n' "$RX_OUT" | tail -n 30
        echo "---"
    } >&2
    spawn_fail "the $KIND process in Rex session session:$SID exited during launch"
fi
if [[ -z "$START_NOTE" ]]; then
    # Every read that counted carried a pid or an exit (FOLLOWUP-3 #2), so a
    # launch reaching here always has HPID.
    if [[ "$HAS_STATUS" == true && "$KIND" == pi ]]; then
        START_NOTE="running (pid ${HPID}); no status report within ${CONFIRM_SECS}s — Pi's OSC 7501 reports not confirmed yet (state reads working until one arrives)"
    elif [[ "$HAS_STATUS" == true ]]; then
        START_NOTE="running (pid ${HPID}); no status report within ${CONFIRM_SECS}s — hooks not confirmed yet (state reads working until one arrives)"
    else
        START_NOTE="running (pid ${HPID}); this server has no program_status, so state can only say working or dead"
    fi
fi
if [[ $BLOCKED_AT_START -eq 1 ]]; then
    echo "WARNING: rex worker $LABEL started but is blocked at startup. Answer it in the Rex app (session '$LABEL'); the opening prompt runs after that." >&2
fi

echo "handle: $HANDLE"
echo "worktree: $WT_PATH"
echo "branch: $BRANCH"
[[ -n "$BASE_LINE" ]] && echo "base: $BASE_LINE"
if [[ "$KIND" == pi ]]; then
    if [[ "$R_PROVIDER" == openrouter ]]; then
        PI_ROUTE="upstream $R_UPSTREAM only, no fallbacks; key: keychain item $R_KEY, read inside the worker"
    else
        PI_ROUTE="LM Studio on 127.0.0.1:1234, no key"
    fi
    echo "model: pi/${R_PROVIDER}/${MODEL} (rex: pi via bin/pi-worker.sh; harness pi, provider $R_PROVIDER, $PI_ROUTE; data class $R_CLASS; no permission modes in Pi; pinned)"
else
    echo "model: ${AGENT}/${MODEL} (rex: $KIND, ${PERM_ARGS[*]:-no permission flags}; pinned)"
fi
echo "session: $LABEL (session:$SID on $SERVER_DESC: $START_NOTE; open it: Rex app or iOS app session picker -> '$LABEL')"
exit 0
