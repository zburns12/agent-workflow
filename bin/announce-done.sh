#!/usr/bin/env bash
#
# announce-done.sh — worker completion hand-off.
# Sends a completion message into the orchestrator's cmux surface so it
# wakes and runs the verify procedure without Zach relaying.
#
# Usage: announce-done.sh <client-slug>/<task-slug> [status-word]
#   status-word: finished (default) | gates-failed
#
# The orchestrator surface is resolved from a registration file written
# at orchestrator startup (see SKILL.md); falls back to a no-op with a
# warning so a worker never dies on the hand-off step.

set -u

TASK_ID="${1:?usage: announce-done.sh <client>/<slug> [finished|gates-failed]}"
STATUS="${2:-finished}"
REG_FILE="$HOME/code/agent-workflow/orchestrator/.surface-ref"

command -v cmux >/dev/null 2>&1 || { echo "warn: cmux CLI not found; skipping hand-off" >&2; exit 0; }
[[ -f "$REG_FILE" ]] || { echo "warn: orchestrator surface not registered ($REG_FILE missing); skipping hand-off" >&2; exit 0; }

SURFACE=$(cat "$REG_FILE")
cmux send --surface "$SURFACE" "Worker ${TASK_ID}: ${STATUS}. Run the verify procedure for this task.
" || echo "warn: hand-off send failed; Zach will relay manually" >&2

exit 0
