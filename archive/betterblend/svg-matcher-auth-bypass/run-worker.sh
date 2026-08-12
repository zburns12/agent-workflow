#!/usr/bin/env bash
# Launch the dispatched worker for betterblend/svg-matcher-auth-bypass (LYS-482).
set -u
WT="/Users/zachburns/code/.worktrees/betterblend/svg-matcher-auth-bypass"
cd "$WT" || exit 1
exec claude --permission-mode auto --model sonnet "$(cat "$WT/.agent/SPEC.md")"
