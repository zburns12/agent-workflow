#!/usr/bin/env bash
# Launch the dispatched worker for betterblend/outreach-enrichment-engine (LYS-415).
set -u
WT="/Users/zachburns/code/.worktrees/betterblend/outreach-enrichment-engine"
cd "$WT/apps/outreach" || exit 1
exec claude --permission-mode auto --model opus "$(cat "$WT/.agent/SPEC.md")"
