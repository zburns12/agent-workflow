#!/usr/bin/env bash
# Launch the dispatched worker for betterblend/staff-location-scope (LYS-483).
set -u
WT="/Users/zachburns/code/.worktrees/betterblend/staff-location-scope"
cd "$WT/apps/outreach" || exit 1
exec claude --permission-mode auto --model opus "$(cat "$WT/.agent/SPEC.md")"
