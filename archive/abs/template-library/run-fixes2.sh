#!/usr/bin/env bash
# Worker launch — ABS / template-library PASS 3. T3, Opus.
# Dispatched by the orchestrator. Spec: .agent/FIXES2.md

set -u
cd "$(dirname "$0")/.."

echo "── worker: ABS / template-library — pass 3 ──"
echo "branch: $(git branch --show-current)  head: $(git log --oneline -1)"
echo

exec claude --permission-mode acceptEdits --model opus \
  "Read .agent/FIXES2.md in this worktree and implement it end to end.

Background first: .agent/SPEC.md is the original brief, .agent/FIXES.md was the previous fix pass, and .agent/SUMMARY.md records what passes 1 and 2 built. Both earlier passes are verified good — gates green, seeded template copy byte-identical to what the client sends today, migration re-runnable, live-send gate untouched. Do NOT redesign any of it. Read AGENTS.md at the repo root too.

FIXES2.md is your complete brief: exactly two changes. It also lists items that were deliberately left alone — do not fix those, and do not tidy them in passing. Follow it exactly and do not ask clarifying questions; where something is ambiguous, make the conservative call and record it.

Item 1 is a state-corrupting bug in a live client send path: pay close attention to its scope boundary (send-wide operator inputs are validated up front; per-recipient data must keep failing only its own recipient). Verify behaviour in simulate mode rather than assuming it, and demonstrate the three listed cases.

When done, run ./gates.sh from the repo root. If gates fail, fix from the failure output and retry ONCE; if still red, stop and write what you tried into .agent/SUMMARY.md.

Then APPEND a '## Pass 3' section to .agent/SUMMARY.md, keeping the pass 1 and pass 2 content intact.

Commit as ONE new commit on top of 0fa62bb — do not amend, rebase or squash. Hard stop there: do NOT merge, do NOT push to main, do NOT deploy, and do NOT apply the migration to the hosted Supabase project."
