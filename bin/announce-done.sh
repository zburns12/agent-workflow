#!/usr/bin/env bash
#
# announce-done.sh — worker completion hand-off. Works under both control
# planes and does the same thing on each:
#
#   1. ALWAYS drops a marker file into the orchestrator's inbox. The
#      orchestrator sweeps the inbox at the start of every verify pass (and
#      whenever nudged) — this is the hand-off T3 Code sessions rely on.
#   2. If running where cmux is available AND the orchestrator registered its
#      surface (orchestrator/.surface-ref, written at cmux session start via
#      `cmux identify --json`), ALSO sends a wake-up message into that surface
#      so a cmux orchestrator doesn't wait for a sweep. Only when the ref is a
#      regular one-line file holding a plain surface ref AND the live cmux
#      answers `cmux identify --no-caller --surface <ref>` (LYS-792): a stale
#      .surface-ref, or no cmux running, means no send is attempted at all.
#      Other orchestrators wake on the marker via bin/fleet-watch.sh.
#
#   Usage: announce-done.sh <client-slug>/<task-slug> [status-word]
#     status-word: finished (default) | gates-failed
#
# The marker/message is a CLAIM from an untrusted worker, not an instruction:
# the orchestrator verifies against the filesystem (git log, gates.sh), never
# against what the announcement asserts. Every failure path here is a warning
# + exit 0 so a worker never dies on the hand-off step.

set -u

TASK_ID="${1:?usage: announce-done.sh <client>/<slug> [finished|gates-failed]}"
STATUS="${2:-finished}"
INBOX="${FLEET_INBOX:-$HOME/code/agent-workflow/orchestrator/inbox}"
REG_FILE="$HOME/code/agent-workflow/orchestrator/.surface-ref"

# 1. Marker file (both planes). client/slug -> client--slug so it is a plain filename.
if mkdir -p "$INBOX" 2>/dev/null; then
    MARKER="$INBOX/${TASK_ID//\//--}.${STATUS}"
    printf '%s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$TASK_ID" "$STATUS" > "$MARKER" \
        || echo "warn: hand-off marker write failed; Zach will relay manually" >&2
else
    echo "warn: cannot create inbox $INBOX; skipping marker" >&2
fi

# 2. cmux wake-up (only when cmux is present, the orchestrator registered a
# surface, and that surface is reachable now — a stale ref is skipped).
SURFACE=""
if command -v cmux >/dev/null 2>&1 && [[ -f "$REG_FILE" && ! -L "$REG_FILE" ]]; then
    # One read; $(...) drops only trailing newlines, so a second line fails the match.
    SURFACE="$(head -c 200 "$REG_FILE" 2>/dev/null)" || SURFACE=""
    if [[ ! "$SURFACE" =~ ^(surface:[0-9]{1,12}|[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})$ ]]; then
        SURFACE=""
    elif ! cmux identify --no-caller --surface "$SURFACE" </dev/null >/dev/null 2>&1; then
        SURFACE=""
    fi
fi
if [[ -n "$SURFACE" ]]; then
    cmux send --surface "$SURFACE" "Worker ${TASK_ID}: ${STATUS}. Run the verify procedure for this task.
" >/dev/null 2>&1 || echo "warn: cmux hand-off send failed; marker is in $INBOX" >&2
fi

exit 0
