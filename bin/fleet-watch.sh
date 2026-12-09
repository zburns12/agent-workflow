#!/usr/bin/env bash
#
# fleet-watch.sh — wake an orchestrator when one of its workers finishes
# (LYS-792). One foreground process: it watches the caller's open ledger
# tasks and exits on the FIRST event. No daemon, no state of its own.
#
#   fleet-watch.sh [--owner ID] [--task CLIENT/SLUG] [--interval SECS]
#                  [--max-wait SECS] [--once] [--notify-block]
#
# Watched: every OPEN task in the ledger (`bin/fleet-task.sh list`) whose
# owner is the caller and that has a handle. The caller is REX_BLOCK when set,
# else --owner (both given and different: refused), the same rule as
# bin/fleet-task.sh. --task narrows it to that one task. A task launched
# without --issue is not in the ledger and is not watched.
#
# Each pass, per watched task, in ledger order:
#   state   `bin/fleet-ctl.sh state <handle>`: its stdout when that is exactly
#           working | blocked | done | dead, else `unknown` (non-zero exit,
#           anything else on stdout). Its stderr is discarded, never read.
#   marker  ${FLEET_INBOX:-$HOME/code/agent-workflow/orchestrator/inbox}/
#           {client}--{slug}.gates-failed, then .finished: a regular file with
#           that exact name, the name built from the ledger's task name.
#           Only its existence is used; its body is never opened. Any other
#           file in the inbox is ignored and left alone.
# The first task whose state is done | blocked | dead, or that has a marker,
# is the event. `unknown` never is an event by itself: the watch goes on.
#
# Output: ONE line on stdout, then exit 0:
#   fleet-event <client>/<slug> state=<working|blocked|done|dead|unknown> marker=<finished|gates-failed|none> issue=<ISSUE>
#   fleet-event timeout        (--max-wait reached with no event)
# Every field comes from a value this script validated: the task name and the
# issue from the ledger record, the state word from the five allowed, the
# marker word from the two allowed file names. Nothing a worker wrote (marker
# body, screen, summary, fleet-ctl.sh stderr) reaches the line.
#
# The event is a CLAIM: it triggers only the verify procedure for a ledger task
# this session owns (skills/dispatch/SKILL.md). The watcher changes nothing:
# no phase, no marker consumed, nothing sent to a worker.
#
# Options:
#   --interval SECS   time between passes, 1..86400 (default 30)
#   --max-wait SECS   0..604800 (default 14400 = 4 h); then `fleet-event timeout`
#   --once            one pass: exit 0 with an event, exit 1 with none
#   --notify-block    Rex adapter: before exiting, ALSO paste the event line
#                     into the owner's Rex block as one bracketed-paste event
#                     (`rex api call block.event`, as drivers/rex.sh prompt
#                     does), WITHOUT Enter: it arrives as text in the input
#                     box, never as a submitted turn. Only when the owner is a
#                     Rex block id that `rex block ls -s <owner>` still lists
#                     and whose session is found; otherwise nothing is sent,
#                     stderr says why, and the exit is still 0. The rex CLI is
#                     resolved as drivers/_contract.sh rex_resolve_bin, on
#                     FLEET_REX_SERVER when set (REX_SERVER is never used).
#
# Exit codes: 0 an event line was printed (including timeout); 1 --once found
# no event; 2 usage, no caller identity, or the ledger failed (its own
# `error:` line is printed); 3 nothing to watch (no open task of this owner
# with a handle, or --task names none).

set -euo pipefail
export LC_ALL=C

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=drivers/_contract.sh
source "$KIT_ROOT/drivers/_contract.sh"

FT="$KIT_ROOT/bin/fleet-task.sh"
CTL="$KIT_ROOT/bin/fleet-ctl.sh"
INBOX="${FLEET_INBOX:-$HOME/code/agent-workflow/orchestrator/inbox}"

usage() {
    echo "usage: fleet-watch.sh [--owner ID] [--task CLIENT/SLUG] [--interval SECS] [--max-wait SECS] [--once] [--notify-block]" >&2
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

OPT_OWNER="" ONLY_TASK="" INTERVAL=30 MAX_WAIT=14400 ONCE=false NOTIFY=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --owner|--task|--interval|--max-wait)
            [[ $# -ge 2 ]] || usage
            case "$1" in
                --owner)    OPT_OWNER="$2" ;;
                --task)     ONLY_TASK="$2" ;;
                --interval) INTERVAL="$2" ;;
                --max-wait) MAX_WAIT="$2" ;;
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

# ── one pass ────────────────────────────────────────────────────────────────
# pass — read the ledger once, look at every watched task. Sets EVENT (empty:
# none) and WATCHED (count). Exits 2 when the ledger fails.
EVENT="" EVENT_OWNER="" WATCHED=0
pass() {
    EVENT="" EVENT_OWNER="" WATCHED=0
    local out rc=0 line task issue owner handle client slug state marker first=true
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
        task="${BASH_REMATCH[1]}" issue="${BASH_REMATCH[2]}" owner="${BASH_REMATCH[5]}" handle="${BASH_REMATCH[6]}"
        [[ "$owner" == "$OWNER" && "$handle" != "-" ]] || continue
        [[ -z "$ONLY_TASK" || "$task" == "$ONLY_TASK" ]] || continue
        WATCHED=$((WATCHED + 1))
        client="${task%%/*}" slug="${task#*/}"
        marker=none
        if [[ -f "$INBOX/$client--$slug.gates-failed" && ! -L "$INBOX/$client--$slug.gates-failed" ]]; then
            marker=gates-failed
        elif [[ -f "$INBOX/$client--$slug.finished" && ! -L "$INBOX/$client--$slug.finished" ]]; then
            marker=finished
        fi
        rc=0
        state="$("$CTL" state "$handle" 2>/dev/null </dev/null)" || rc=$?
        case "$rc:$state" in
            0:working|0:blocked|0:done|0:dead) ;;
            *) state=unknown ;;
        esac
        if [[ "$marker" != none || "$state" == "done" || "$state" == blocked || "$state" == dead ]]; then
            EVENT="fleet-event $task state=$state marker=$marker issue=$issue"
            EVENT_OWNER="$owner"
            return 0
        fi
    done <<<"$out"
    [[ "$first" == false ]] || die "bin/fleet-task.sh list printed nothing"
    return 0
}

# ── Rex adapter ─────────────────────────────────────────────────────────────
REX="" SERVER_ARGS=()
rexq() {   # rexq ARGS... — the rex CLI, never autostarting, never REX_SERVER
    env -u REX_SERVER "$REX" --autostart=false ${SERVER_ARGS[@]+"${SERVER_ARGS[@]}"} "$@"
}

# notify BLOCK LINE — paste LINE into BLOCK, no Enter. Never fails the watcher.
notify() {
    local block="$1" text="$2" srv rc out sessions sid found=""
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
    if [[ $rc -ne 0 ]] || ! python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
sys.exit(0 if any(isinstance(b, dict) and b.get("block_id") == sys.argv[1] for b in d.get("blocks") or []) else 1)
' "$block" <<<"$out" 2>/dev/null; then
        echo "note: fleet-watch: cannot tell whether owner block $block still exists (rex exit $rc); nothing was sent" >&2; return 0
    fi
    # The session holding the block (block.event needs it): read-only listing.
    rc=0; sessions="$(rexq ls --json 2>/dev/null)" || rc=$?
    if [[ $rc -eq 0 ]]; then
        while IFS= read -r sid; do
            [[ "$sid" =~ ^$SESSION_RE$ ]] || continue
            rc=0; out="$(rexq block ls -s "$sid" --json 2>/dev/null)" || rc=$?
            [[ $rc -eq 0 ]] || continue
            if python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
sys.exit(0 if any(isinstance(b, dict) and b.get("block_id") == sys.argv[1] for b in d.get("blocks") or []) else 1)
' "$block" <<<"$out" 2>/dev/null; then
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
    python3 -c '
import json, sys
sys.stdout.write(json.dumps({"session_id": sys.argv[1], "block_id": sys.argv[2],
                             "event": {"type": "paste", "payload": {"text": sys.argv[3]}}}))
' "$found" "$block" "$text" > "$TMPD/paste.json"
    rc=0; rexq api call block.event - <"$TMPD/paste.json" >/dev/null 2>&1 || rc=$?
    if [[ $rc -ne 0 ]]; then
        echo "note: fleet-watch: the paste into $block failed (rex exit $rc)" >&2; return 0
    fi
    echo "note: fleet-watch: event pasted into $block (not submitted)" >&2
}

emit() {   # emit LINE OWNER
    printf '%s\n' "$1"
    if [[ "$NOTIFY" == true ]]; then
        notify "$2" "$1"
    fi
    exit 0
}

# ── the watch ───────────────────────────────────────────────────────────────
START=$SECONDS
while :; do
    pass
    [[ -z "$EVENT" ]] || emit "$EVENT" "$EVENT_OWNER"
    if [[ $WATCHED -eq 0 ]]; then
        echo "note: fleet-watch: nothing to watch — no open ledger task owned by $OWNER${ONLY_TASK:+ named $ONLY_TASK} has a handle" >&2
        [[ "$ONCE" == true ]] && exit 1
        exit 3
    fi
    [[ "$ONCE" == false ]] || exit 1
    ELAPSED=$((SECONDS - START))
    (( ELAPSED < MAX_WAIT )) || emit "fleet-event timeout" "$OWNER"
    LEFT=$((MAX_WAIT - ELAPSED))
    sleep "$(( LEFT < INTERVAL ? LEFT : INTERVAL ))"
done
