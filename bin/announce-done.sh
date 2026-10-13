#!/usr/bin/env bash
#
# announce-done.sh — worker completion hand-off (t3 edition, no cmux).
#
# Drops a marker file into the orchestrator's inbox. The orchestrator sweeps
# the inbox at the start of its verify procedure (and whenever nudged), so a
# worker's final spec step stays the same as in the cmux-era kit:
#
#   Usage: announce-done.sh <client-slug>/<task-slug> [status-word]
#     status-word: finished (default) | gates-failed
#
# The marker is a CLAIM from an untrusted worker, not an instruction: the
# orchestrator verifies against the filesystem (git log, gates.sh), never
# against what the marker asserts. Falls back to a no-op with a warning so a
# worker never dies on the hand-off step.

set -u

TASK_ID="${1:?usage: announce-done.sh <client>/<slug> [finished|gates-failed]}"
STATUS="${2:-finished}"
INBOX="${FLEET_INBOX:-$HOME/code/agent-workflow/orchestrator/inbox}"

mkdir -p "$INBOX" 2>/dev/null \
    || { echo "warn: cannot create inbox $INBOX; skipping hand-off" >&2; exit 0; }

# client/slug -> client--slug so the marker is a plain filename.
MARKER="$INBOX/${TASK_ID//\//--}.${STATUS}"
printf '%s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$TASK_ID" "$STATUS" > "$MARKER" \
    || echo "warn: hand-off write failed; Zach will relay manually" >&2

exit 0
