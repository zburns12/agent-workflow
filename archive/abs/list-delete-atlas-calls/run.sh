#!/usr/bin/env bash
# Worker launcher for abs/list-delete-atlas-calls (Tier-A, T3/Opus).
set -euo pipefail
cd "$(dirname "$0")/.."   # worktree root

PROMPT='You are an implementation worker. Read .agent/SPEC.md in full and implement it exactly. It defines two features (delete a list; Atlas Make Call on all lists, live). When done, follow the Worker protocol at the bottom of the spec: run ./gates.sh at the worktree repo root (retry once on failure, then stop), and write .agent/SUMMARY.md (what changed by file, gate output tail, assumptions, and the drafted client note). HARD STOP: never deploy, push, or merge. Branch only.'

exec claude --permission-mode acceptEdits --model opus "$PROMPT"
