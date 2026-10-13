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
#      so a cmux orchestrator doesn't wait for a sweep.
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

# 2. cmux wake-up (only when cmux is present and the orchestrator registered).
if command -v cmux >/dev/null 2>&1 && [[ -f "$REG_FILE" ]]; then
    SURFACE="$(cat "$REG_FILE")"
    cmux send --surface "$SURFACE" "Worker ${TASK_ID}: ${STATUS}. Run the verify procedure for this task.
" >/dev/null 2>&1 || echo "warn: cmux hand-off send failed; marker is in $INBOX" >&2
fi

exit 0
