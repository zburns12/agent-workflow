#!/usr/bin/env bash
# Worker launch — ABS / template-library (T3, Opus via Claude Code).
# Dispatched by the orchestrator. Spec: .agent/SPEC.md

set -u
cd "$(dirname "$0")/.."

echo "── installing deps (fresh worktree) ──"
npm install --no-audit --no-fund 2>&1 | tail -5

echo
echo "── worker: ABS / template-library ──"
echo "branch: $(git branch --show-current)  base: $(git log --oneline -1)"
echo

exec claude --permission-mode acceptEdits --model opus \
  "Read .agent/SPEC.md in this worktree and implement it end to end.

That spec is your complete brief: task, definition of done, constraints, canonical examples to imitate, and the assumptions already resolved for you. Follow it exactly and do not ask clarifying questions — where something is still ambiguous, make the conservative call and record it in .agent/SUMMARY.md.

Read AGENTS.md at the repo root before you start writing code.

When the implementation is complete, run ./gates.sh from the repo root. If gates fail, fix from the failure output and retry ONCE; if still red, stop and write what you tried and the remaining failure into .agent/SUMMARY.md.

Then write .agent/SUMMARY.md: what changed (by file), gate results, any assumptions you made beyond the spec, and the drafted share-with-client message for Nick.

Hard stop at the branch: commit your work, but do NOT merge, do NOT push to main, do NOT deploy, and do NOT apply the migration to the hosted Supabase project."
