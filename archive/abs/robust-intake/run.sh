#!/usr/bin/env bash
# Launches the T3 worker interactively (watchable in the cmux pane).
cd "$(dirname "$0")/.." || exit 1
exec claude --model opus --permission-mode acceptEdits "Read .agent/SPEC.md in this worktree and implement it completely, in the four ordered parts. Follow the Worker rules exactly: fix and retry gates once, HARD STOP (no git push, no deploy, no prod migration, no live enrichment), and write .agent/SUMMARY.md at the worktree root when done. Work only inside this worktree."
