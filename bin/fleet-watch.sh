#!/usr/bin/env bash
#
# fleet-watch.sh — wake an orchestrator when one of its workers finishes
# (LYS-792). One foreground process: it watches the caller's ledger tasks
# that wait on a worker and exits after the first pass that finds an event.
# No daemon, no state of its own.
#
#   fleet-watch.sh [--owner ID] [--task CLIENT/SLUG] [--interval SECS]
#                  [--max-wait SECS] [--state-timeout SECS] [--once]
#                  [--notify-block]
#
# Watched: every ledger task (`bin/fleet-task.sh list`) whose owner is the
# caller, that has a handle, and whose phase is `dispatched` or `follow-up` —
# the two phases in which the orchestrator waits for the worker. A task in
# verifying / in-review / merged / closed / abandoned is not watched and its
# markers are left alone: picking an event up means `fleet-task.sh phase
# <task> verifying`, and sending a follow-up means `phase <task> follow-up`,
# which re-arms the watch for it. The caller is REX_BLOCK when set, else
# --owner (both given and different: refused), the same rule as
# bin/fleet-task.sh. --task narrows it to that one task. A task launched
# without --issue is not in the ledger and is not watched.
#
# Each pass reads the ledger once, then per watched task, in ledger order
# (sorted by client, then slug):
#   marker  FIRST, ${FLEET_INBOX:-$HOME/code/agent-workflow/orchestrator/inbox}/
#           {client}--{slug}.gates-failed, then .finished: a regular file (not
#           a symlink) with that exact name, built from the ledger's task
#           name. Only its existence is used; its body is never opened. Any
#           other inbox file is ignored and left alone. When ANOTHER open
#           ledger record (any owner, any non-terminal phase) encodes to the
#           same file name — `acme/api--fix` and `acme--api/fix` both give
#           `acme--api--fix`; compared case-insensitively, as macOS file names
#           are — the marker is ambiguous: it is ignored for events, left in
#           place, and one `warn:` line names the two tasks (once per run).
#   state   `bin/fleet-ctl.sh state <handle>` with a deadline (--state-timeout,
#           capped by what is left of --max-wait). When --max-wait is already
#           spent the query is skipped (`unknown`) and the pass ends in the
#           timeout. Its stdout when that is exactly working | blocked | done |
#           dead with exit 0, else `unknown` — a non-zero exit, anything else on
#           stdout, or an expired deadline (the query's whole process group gets
#           TERM, 1 s grace, then KILL). The query runs with TMPDIR inside the
#           watcher's own private temp directory, emptied after each query and
#           removed on exit. Its stderr is discarded, never read.
# A task has an event when it has a marker (whatever the state, `unknown`
# included) or its state is done | blocked | dead. `unknown` alone never is an
# event: the watch goes on. --max-wait is checked after every pass.
#
# Output: one line per task with an event, all of them from that pass, in
# ledger order, then exit 0:
#   fleet-event <client>/<slug> state=<working|blocked|done|dead|unknown> marker=<finished|gates-failed|none> issue=<ISSUE>
#   fleet-event timeout        (--max-wait reached with no event; alone)
# Every field comes from a value this script validated: the task name and the
# issue from the ledger record, the state word from the five allowed, the
# marker word from the two allowed file names. Nothing a worker wrote (marker
# body, screen, summary, fleet-ctl.sh stderr) reaches a line.
#
# An event is a CLAIM: it triggers only the verify procedure for a ledger task
# this session owns (skills/dispatch/SKILL.md). The watcher changes nothing:
# no phase, no marker consumed, nothing sent to a worker.
#
# Options:
#   --interval SECS       time between passes, 1..86400 (default 30)
#   --max-wait SECS       0..604800 (default 14400 = 4 h); then `fleet-event timeout`
#   --state-timeout SECS  deadline of one state query, 1..600 (default 10)
#   --once                one pass: exit 0 with an event, exit 1 with none
#   --notify-block        Rex adapter: before exiting, ALSO paste the event
#                         line(s) into the owner's Rex block as paste events
#                         (`rex api call block.event`, as drivers/rex.sh prompt
#                         does), WITHOUT Enter: text in the input box, never a
#                         submitted turn. One paste per line; between lines a
#                         separate "\n" paste only when the block has bracketed
#                         paste ON (so it cannot submit), else a "  " paste.
#                         Only when the owner is a Rex block id that `rex block
#                         ls -s <owner>` still lists and whose session is found;
#                         otherwise nothing is sent, stderr says why, and the
#                         exit is still 0. The rex CLI is resolved as
#                         drivers/_contract.sh rex_resolve_bin, on
#                         FLEET_REX_SERVER when set (REX_SERVER is never used).
#
# Exit codes: 0 event line(s) printed (including timeout); 1 --once found no
# event; 2 usage, no caller identity, or the ledger failed (its own `error:`
# line is printed); 3 nothing to watch (no task of this owner with a handle in
# dispatched / follow-up, or --task names none).

set -euo pipefail
export LC_ALL=C

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=drivers/_contract.sh
source "$KIT_ROOT/drivers/_contract.sh"

FT="$KIT_ROOT/bin/fleet-task.sh"
CTL="$KIT_ROOT/bin/fleet-ctl.sh"
INBOX="${FLEET_INBOX:-$HOME/code/agent-workflow/orchestrator/inbox}"

usage() {
    echo "usage: fleet-watch.sh [--owner ID] [--task CLIENT/SLUG] [--interval SECS] [--max-wait SECS] [--state-timeout SECS] [--once] [--notify-block]" >&2
    exit 2
}
die() { echo "error: fleet-watch: $*" >&2; exit 2; }

TASK_RE='[A-Za-z0-9][A-Za-z0-9_-]{0,63}/[A-Za-z0-9][A-Za-z0-9_-]{0,127}'
ISSUE_RE='[A-Z][A-Z0-9]{0,9}-[1-9][0-9]{0,8}'
OWNER_RE='[A-Za-z0-9._:@+-]{1,128}'
BLOCK_RE='block:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
SESSION_RE='session:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
# One `list` line: task issue phase delivery owner handle, tab-separated,
# matched on the raw line (S3: IFS=$'\t' read collapses empty fields).
LIST_RE="^($TASK_RE)	($ISSUE_RE)	([a-z-]{1,32})	([a-z-]{1,32})	($OWNER_RE)	([!-~]+)\$"

OPT_OWNER="" ONLY_TASK="" INTERVAL=30 MAX_WAIT=14400 STATE_TIMEOUT=10 ONCE=false NOTIFY=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --owner|--task|--interval|--max-wait|--state-timeout)
            [[ $# -ge 2 ]] || usage
            case "$1" in
                --owner)         OPT_OWNER="$2" ;;
                --task)          ONLY_TASK="$2" ;;
                --interval)      INTERVAL="$2" ;;
                --max-wait)      MAX_WAIT="$2" ;;
                --state-timeout) STATE_TIMEOUT="$2" ;;
            esac
            shift 2 ;;
        --once)         ONCE=true; shift ;;
        --notify-block) NOTIFY=true; shift ;;
        -h|--help)      usage ;;
        *)              usage ;;
    esac
done
[[ "$INTERVAL" =~ ^[0-9]{1,6}$ ]] || die "--interval must be a whole number of seconds, 1..86400"
INTERVAL=$((10#$INTERVAL))
(( INTERVAL >= 1 && INTERVAL <= 86400 )) || die "--interval must be a whole number of seconds, 1..86400"
[[ "$MAX_WAIT" =~ ^[0-9]{1,6}$ ]] || die "--max-wait must be a whole number of seconds, 0..604800"
MAX_WAIT=$((10#$MAX_WAIT))
(( MAX_WAIT <= 604800 )) || die "--max-wait must be a whole number of seconds, 0..604800"
[[ "$STATE_TIMEOUT" =~ ^[0-9]{1,6}$ ]] || die "--state-timeout must be a whole number of seconds, 1..600"
STATE_TIMEOUT=$((10#$STATE_TIMEOUT))
(( STATE_TIMEOUT >= 1 && STATE_TIMEOUT <= 600 )) || die "--state-timeout must be a whole number of seconds, 1..600"
if [[ -n "$ONLY_TASK" && ! "$ONLY_TASK" =~ ^$TASK_RE$ ]]; then
    die "--task must be {client}/{slug} ([A-Za-z0-9][A-Za-z0-9_-]*)"
fi

# The caller: the ledger's owner rule.
OWNER="${REX_BLOCK:-}"
if [[ -n "$OWNER" ]]; then
    [[ "$OWNER" =~ ^$OWNER_RE$ ]] || die "REX_BLOCK is not a valid owner id"
    [[ -z "$OPT_OWNER" || "$OPT_OWNER" == "$OWNER" ]] \
        || die "--owner differs from REX_BLOCK: the owner is the Rex block when REX_BLOCK is set"
elif [[ -n "$OPT_OWNER" ]]; then
    [[ "$OPT_OWNER" =~ ^$OWNER_RE$ ]] || die "--owner is not a valid id ([A-Za-z0-9._:@+-], at most 128)"
    OWNER="$OPT_OWNER"
else
    die "no caller identity: REX_BLOCK is not set and no --owner <id> was given"
fi

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/fleet-watch.XXXXXX")" && [[ -d "$TMPD" ]] || die "cannot create a temporary directory"
trap 'rm -rf "${TMPD:?}"' EXIT
# The state queries' TMPDIR: whatever a killed query leaves there (drivers
# remove their temp files only when their backend call returns) goes with
# TMPD on every exit path, and is emptied after each query.
QTMP="$TMPD/q"
mkdir -m 700 "$QTMP" 2>/dev/null && [[ -d "$QTMP" && ! -L "$QTMP" ]] || die "cannot create $QTMP"

# ── bounded state query ─────────────────────────────────────────────────────
# Runs ARGV in its own session (so its process group is exactly the query and
# its children), returns its exit code and stdout; on the deadline sends the
# whole group TERM, waits up to 1 s, then KILL, and exits 124 with no output.
BOUNDED_PY='
import os, signal, subprocess, sys
limit = float(sys.argv[1])
try:
    p = subprocess.Popen(sys.argv[2:], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, start_new_session=True)
except OSError:
    sys.exit(126)
try:
    out, _ = p.communicate(timeout=limit)
except subprocess.TimeoutExpired:
    try:
        os.killpg(p.pid, signal.SIGTERM)
    except OSError:
        pass
    try:
        p.wait(timeout=1)
    except subprocess.TimeoutExpired:
        pass
    try:
        os.killpg(p.pid, signal.SIGKILL)   # stragglers in the group, if any
    except OSError:
        pass
    try:
        p.wait(timeout=2)
    except subprocess.TimeoutExpired:
        pass
    sys.exit(124)
sys.stdout.buffer.write(out)
sys.exit(p.returncode if p.returncode >= 0 else 125)
'
query_state() {   # query_state HANDLE SECS — prints the state word (or unknown)
    local out rc=0
    out="$(TMPDIR="$QTMP" python3 -I -c "$BOUNDED_PY" "$2" "$CTL" state "$1")" || rc=$?
    find "$QTMP" -mindepth 1 -delete 2>/dev/null || true
    case "$rc:$out" in
        0:working|0:blocked|0:done|0:dead) printf '%s\n' "$out" ;;
        *) echo unknown ;;
    esac
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# ── one pass ────────────────────────────────────────────────────────────────
# pass — read the ledger once, look at every watched task. Sets EVENTS (one
# line per task with an event, ledger order) and WATCHED (count). Exits 2 when
# the ledger fails.
EVENTS=() WATCHED=0 WARNED=" "
pass() {
    EVENTS=() WATCHED=0
    local out rc=0 line first=true i j n=0 client slug state marker name left secs
    local -a T=() I=() P=() O=() H=() K=()
    out="$("$FT" list 2>"$TMPD/ft.err")" || rc=$?
    if [[ $rc -ne 0 ]]; then
        line="$(grep -m1 '^error: ' "$TMPD/ft.err" || true)"
        [[ -n "$line" ]] || line="$(grep -m1 '^REFUSED: ' "$TMPD/ft.err" || true)"
        echo "${line:-error: fleet-watch: bin/fleet-task.sh list exited $rc}" | tr -d '\000-\010\013-\037\177' >&2
        exit 2
    fi
    while IFS= read -r line; do
        if [[ "$first" == true ]]; then
            first=false
            [[ "$line" == "# task	issue	phase	delivery	owner	handle" ]] || die "unexpected header from bin/fleet-task.sh list"
            continue
        fi
        [[ "$line" =~ $LIST_RE ]] || die "unexpected line from bin/fleet-task.sh list"
        T[n]="${BASH_REMATCH[1]}" I[n]="${BASH_REMATCH[2]}" P[n]="${BASH_REMATCH[3]}"
        O[n]="${BASH_REMATCH[5]}" H[n]="${BASH_REMATCH[6]}"
        K[n]="$(lower "${T[n]%%/*}--${T[n]#*/}")"     # the marker name it encodes to
        n=$((n + 1))
    done <<<"$out"
    [[ "$first" == false ]] || die "bin/fleet-task.sh list printed nothing"

    for (( i = 0; i < n; i++ )); do
        [[ "${O[i]}" == "$OWNER" && "${H[i]}" != "-" ]] || continue
        [[ "${P[i]}" == dispatched || "${P[i]}" == follow-up ]] || continue
        [[ -z "$ONLY_TASK" || "${T[i]}" == "$ONLY_TASK" ]] || continue
        WATCHED=$((WATCHED + 1))
        client="${T[i]%%/*}" slug="${T[i]#*/}"
        # 1. the inbox, before any state query
        marker=none
        for name in gates-failed finished; do
            if [[ -f "$INBOX/$client--$slug.$name" && ! -L "$INBOX/$client--$slug.$name" ]]; then
                marker="$name"; break
            fi
        done
        if [[ "$marker" != none ]]; then
            for (( j = 0; j < n; j++ )); do
                [[ $j -ne $i && "${K[j]}" == "${K[i]}" ]] || continue
                if [[ "$WARNED" != *" ${T[i]}|${T[j]} "* ]]; then
                    echo "warn: fleet-watch: marker $client--$slug.$marker is ambiguous: ledger tasks ${T[i]} and ${T[j]} both encode to it; ignored, left in place" >&2
                    WARNED="$WARNED${T[i]}|${T[j]} "
                fi
                marker=none
            done
        fi
        # 2. the state, bounded by --state-timeout and what is left of
        # --max-wait; a spent budget skips the query (unknown) — the inbox
        # above is still read, and the caller goes on to the timeout.
        left=$((MAX_WAIT - (SECONDS - START)))
        if (( left <= 0 )); then
            state=unknown
        else
            secs=$(( left < STATE_TIMEOUT ? left : STATE_TIMEOUT ))
            state="$(query_state "${H[i]}" "$secs")"
        fi
        if [[ "$marker" != none || "$state" == "done" || "$state" == blocked || "$state" == dead ]]; then
            EVENTS+=("fleet-event ${T[i]} state=$state marker=$marker issue=${I[i]}")
        fi
    done
    return 0
}

# ── Rex adapter ─────────────────────────────────────────────────────────────
REX="" SERVER_ARGS=()
rexq() {   # rexq ARGS... — the rex CLI, never autostarting, never REX_SERVER
    env -u REX_SERVER "$REX" --autostart=false ${SERVER_ARGS[@]+"${SERVER_ARGS[@]}"} "$@"
}
lists_block() {   # lists_block BLOCK <<<JSON — the block listing names BLOCK
    python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
sys.exit(0 if any(isinstance(b, dict) and b.get("block_id") == sys.argv[1] for b in d.get("blocks") or []) else 1)
' "$1" 2>/dev/null
}

# notify BLOCK LINE... — paste the lines into BLOCK, no Enter. Never fails the watcher.
notify() {
    local block="$1" srv rc out sessions sid found="" bracketed sep k
    shift
    if [[ ! "$block" =~ ^$BLOCK_RE$ ]]; then
        echo "note: fleet-watch: owner $block is not a Rex block id; nothing was sent" >&2; return 0
    fi
    if ! REX="$(rex_resolve_bin)"; then
        echo "note: fleet-watch: no usable rex CLI; nothing was sent" >&2; return 0
    fi
    if ! srv="$(rex_server_address 2>/dev/null)"; then
        echo "note: fleet-watch: FLEET_REX_SERVER is not a usable unix:// address; nothing was sent" >&2; return 0
    fi
    [[ -z "$srv" ]] || SERVER_ARGS=(-S "$srv")
    # Liveness, as bin/fleet-task.sh decides it for takeover.
    rc=0; out="$(rexq block ls -s "$block" --json 2>"$TMPD/rex.err")" || rc=$?
    if [[ $rc -eq 3 ]] && grep -q 'not found' "$TMPD/rex.err"; then
        echo "note: fleet-watch: owner block $block is gone; nothing was sent" >&2; return 0
    fi
    if [[ $rc -ne 0 ]] || ! lists_block "$block" <<<"$out"; then
        echo "note: fleet-watch: cannot tell whether owner block $block still exists (rex exit $rc); nothing was sent" >&2; return 0
    fi
    # The session holding the block (block.event needs it): read-only listing.
    rc=0; sessions="$(rexq ls --json 2>/dev/null)" || rc=$?
    if [[ $rc -eq 0 ]]; then
        while IFS= read -r sid; do
            [[ "$sid" =~ ^$SESSION_RE$ ]] || continue
            rc=0; out="$(rexq block ls -s "$sid" --json 2>/dev/null)" || rc=$?
            if [[ $rc -eq 0 ]] && lists_block "$block" <<<"$out"; then
                found="$sid"; break
            fi
        done < <(python3 -c '
import json, sys
for s in json.loads(sys.stdin.read()).get("sessions") or []:
    if isinstance(s, dict) and isinstance(s.get("session_id"), str):
        print(s["session_id"])
' <<<"$sessions" 2>/dev/null || true)
    fi
    if [[ -z "$found" ]]; then
        echo "note: fleet-watch: no session lists owner block $block; nothing was sent" >&2; return 0
    fi
    # Between lines: a newline only inside bracketed paste (it cannot submit).
    sep="  "
    if [[ $# -gt 1 ]]; then
        rc=0; out="$(rexq block call -s "$found" -b "$block" modes 2>/dev/null)" || rc=$?
        bracketed="$(python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
for m in (d.get("modes") if isinstance(d, dict) else None) or []:
    if isinstance(m, dict) and (m.get("name") in ("bracketed_paste", "bracketed-paste") or m.get("number") == 2004):
        print("true" if m.get("enabled") or m.get("on") or m.get("set") else "false")
        break
else:
    print("unknown")
' <<<"$out" 2>/dev/null)" || bracketed=unknown
        [[ $rc -eq 0 && "$bracketed" == true ]] && sep=$'\n'
        [[ "$sep" == $'\n' ]] || echo "note: fleet-watch: bracketed paste is not confirmed on $block; the $# lines are separated by two spaces" >&2
    fi
    k=0
    for out in "$@"; do
        if (( k > 0 )); then
            paste_one "$found" "$block" "$sep" || return 0
        fi
        paste_one "$found" "$block" "$out" || return 0
        k=$((k + 1))
    done
    echo "note: fleet-watch: $# event line(s) pasted into $block (not submitted)" >&2
}
paste_one() {   # paste_one SESSION BLOCK TEXT — one block.event paste
    local rc=0
    python3 -c '
import json, sys
sys.stdout.write(json.dumps({"session_id": sys.argv[1], "block_id": sys.argv[2],
                             "event": {"type": "paste", "payload": {"text": sys.argv[3]}}}))
' "$1" "$2" "$3" > "$TMPD/paste.json"
    rexq api call block.event - <"$TMPD/paste.json" >/dev/null 2>&1 || rc=$?
    if [[ $rc -ne 0 ]]; then
        echo "note: fleet-watch: a paste into $2 failed (rex exit $rc); the rest was not sent" >&2
        return 1
    fi
}

emit() {   # emit LINE... — print, optionally paste, exit 0
    printf '%s\n' "$@"
    if [[ "$NOTIFY" == true ]]; then
        notify "$OWNER" "$@"
    fi
    exit 0
}

# ── the watch ───────────────────────────────────────────────────────────────
START=$SECONDS
while :; do
    pass
    [[ ${#EVENTS[@]} -eq 0 ]] || emit "${EVENTS[@]}"
    if [[ $WATCHED -eq 0 ]]; then
        echo "note: fleet-watch: nothing to watch — no ledger task owned by $OWNER${ONLY_TASK:+ named $ONLY_TASK} has a handle and the phase dispatched or follow-up" >&2
        [[ "$ONCE" == true ]] && exit 1
        exit 3
    fi
    [[ "$ONCE" == false ]] || exit 1
    ELAPSED=$((SECONDS - START))
    (( ELAPSED < MAX_WAIT )) || emit "fleet-event timeout"
    LEFT=$((MAX_WAIT - ELAPSED))
    sleep "$(( LEFT < INTERVAL ? LEFT : INTERVAL ))"
done
