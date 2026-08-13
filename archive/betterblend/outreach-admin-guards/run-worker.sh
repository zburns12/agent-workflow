#!/usr/bin/env bash
# Launch the dispatched worker for betterblend/outreach-admin-guards (LYS-493).
set -u
WT="/Users/zachburns/code/.worktrees/betterblend/outreach-admin-guards"
cd "$WT/apps/outreach" || exit 1
exec claude --permission-mode auto --model opus "$(cat "$WT/.agent/SPEC.md")"
