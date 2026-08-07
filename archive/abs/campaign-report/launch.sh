#!/usr/bin/env bash
# Worker launcher — ABS / campaign-report (LYS-442), Tier A repo, T3.
# Written by the orchestrator at dispatch. Lives in .agent/ (gitignored).
#
# Interactive TUI on purpose, NOT --print: the permission envelope in
# .claude/settings.json runs the normal path unattended, and anything outside it
# must be able to stall and ring for Zach. A --print worker cannot prompt — it
# would fail the tool call silently instead.
set -euo pipefail

cd /Users/zachburns/code/.worktrees/abs/campaign-report

PREAMBLE='You are the implementer for LYS-442. Your complete spec is below, and
it is also on disk at .agent/SPEC.md in this worktree — reread it there whenever
you need to.

Work autonomously to the end. Do not ask me clarifying questions: where the spec
leaves something ambiguous, make the conservative choice and record it in
.agent/SUMMARY.md. You are on branch agent/abs-campaign-report in a dedicated
worktree; you are push-denied by design, so commit your work and stop at the
branch. The metric-definition table in the spec is authoritative — implement
those definitions exactly, because no gate in this repo can catch a wrong number
on a client-facing report.

--- SPEC ---

'

exec claude \
  --model opus \
  --permission-mode auto \
  "${PREAMBLE}$(cat .agent/SPEC.md)"
