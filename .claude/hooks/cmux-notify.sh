#!/usr/bin/env bash
#
# cmux-notify.sh — bridge Claude Code agent lifecycle events to cmux notifications.
#
# Installed user-wide at ~/.claude/hooks/cmux-notify.sh and wired from
# ~/.claude/settings.json (see claude-hooks-settings.json). Invoked once per
# lifecycle event with a single positional arg:
#
#   done          Stop           — the top-level agent finished its turn
#   subagent-done SubagentStop    — a spawned subagent finished
#   attention     Notification    — the agent needs input / permission
#
# Claude Code pipes the hook payload as JSON on stdin; we use it only to enrich
# the notification (repo name, cwd). cmux notify with no --surface targets the
# calling surface, so a hook running inside a cmux pane rings that pane.
#
# Contract: this script MUST NOT alter agent behavior. It exits 0 unconditionally
# and never writes to stdout/stderr in a way the harness would act on.

event="${1:-done}"

# Slurp the hook payload from stdin (non-blocking; empty if none).
payload=""
if [ ! -t 0 ]; then
  payload="$(cat 2>/dev/null || true)"
fi

# Best-effort repo/context extraction. jq if present; silent fallback otherwise.
repo=""
if [ -n "$payload" ] && command -v jq >/dev/null 2>&1; then
  cwd="$(printf '%s' "$payload" | jq -r '.cwd // .workspace // empty' 2>/dev/null)"
  [ -n "$cwd" ] && repo="$(basename "$cwd")"
fi
# Fall back to the shell's own cwd if the payload gave us nothing.
[ -z "$repo" ] && repo="$(basename "$PWD" 2>/dev/null || echo "")"

case "$event" in
  done)
    title="✅ Claude Code done"
    body="Agent finished its turn."
    ;;
  subagent-done)
    title="🔹 Subagent done"
    body="A subagent finished."
    ;;
  attention)
    title="⏳ Claude Code needs you"
    body="Waiting for input or permission."
    ;;
  *)
    title="Claude Code"
    body="$event"
    ;;
esac

# Only pass --subtitle when we actually have a repo name.
if [ -n "$repo" ]; then
  cmux notify --title "$title" --subtitle "$repo" --body "$body" >/dev/null 2>&1 || true
else
  cmux notify --title "$title" --body "$body" >/dev/null 2>&1 || true
fi

exit 0
