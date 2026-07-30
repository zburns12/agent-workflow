#!/usr/bin/env bash
# Worker launch — ABS / template-library PASS 2 (audit fixes). T3, Opus.
# Dispatched by the orchestrator. Spec: .agent/FIXES.md

set -u
cd "$(dirname "$0")/.."

echo "── worker: ABS / template-library — pass 2 (audit fixes) ──"
echo "branch: $(git branch --show-current)  head: $(git log --oneline -1)"
echo

exec claude --permission-mode acceptEdits --model opus \
  "Read .agent/FIXES.md in this worktree and implement it end to end.

Context you need first: .agent/SPEC.md is the original brief for this task and .agent/SUMMARY.md describes what the previous pass already built and verified. Pass 1 is good work — gates are green and the seeded template copy is byte-identical to what the client sends today. Your job is three specific defect fixes on top of it, NOT a redesign. Read AGENTS.md at the repo root too.

FIXES.md is your complete brief. Follow it exactly and do not ask clarifying questions — where something is ambiguous, make the conservative call and record it.

These are 'wrong copy reaches a real prospect' bugs in a live client send path, so verify behaviour rather than assuming it: the migration must apply twice cleanly, and the seeded templates must still render byte-identically after your render/validation changes.

When done, run ./gates.sh from the repo root. If gates fail, fix from the failure output and retry ONCE; if still red, stop and write what you tried into .agent/SUMMARY.md.

Then APPEND a '## Pass 2 — audit fixes' section to .agent/SUMMARY.md, keeping the pass 1 content intact.

Commit as ONE new commit on top of e9c8652 — do not amend, rebase or squash it. Hard stop there: do NOT merge, do NOT push to main, do NOT deploy, and do NOT apply the migration to the hosted Supabase project."
