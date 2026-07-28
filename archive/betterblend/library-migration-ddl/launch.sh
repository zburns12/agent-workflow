#!/usr/bin/env bash
# Worker launcher for betterblend/library-migration-ddl (LYS-425). T3 = Claude Code / Opus.
set -u
cd "$(dirname "$0")/.." || exit 1

read -r -d '' PROMPT <<'EOF'
You are a dispatched worker in an isolated git worktree. Read .agent/SPEC.md and
execute it end-to-end, exactly as written (LYS-425 / part of the LYS-421 platform
DB consolidation). You are authoring the platform target DDL and proving it on a
THROWAWAY LOCAL dry-run only (Docker `supabase start`). You have NO cloud
credentials — if local Docker is unavailable, STOP and announce gates-failed
rather than reaching any cloud project. Hard limits: never run DDL against the real
betterblend-platform project (herahfrfgdstijhduaqf) or franchise-hub
(muszfnqanwigcmkcefyw); do NOT move any data; do NOT apply Phase 1. Resolve ambiguity conservatively and record it in
.agent/SUMMARY.md; do not ask questions. Honor the hard stop: never merge, push,
rebase, or deploy — stop at the branch. When .agent/SUMMARY.md is written and the
dry-run passed, run:
  ~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/library-migration-ddl finished
If the dry-run cannot be made to pass after one retry, write what failed to
.agent/SUMMARY.md and run the same command with 'gates-failed' instead of 'finished'.
EOF

exec claude --model opus --permission-mode acceptEdits "$PROMPT"
