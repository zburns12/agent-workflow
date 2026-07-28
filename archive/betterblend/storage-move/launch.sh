#!/usr/bin/env bash
# Worker launcher for betterblend/storage-move (LYS-428, Phase 3). T3 = Claude Code / Opus.
set -u
cd "$(dirname "$0")/.." || exit 1

read -r -d '' PROMPT <<'EOF'
You are a dispatched worker in an isolated git worktree. Read .agent/SPEC.md and
execute it end-to-end (LYS-428 / Phase 3 of LYS-421): copy all 949 objects in the
`documents` storage bucket from franchise-hub to betterblend-platform, preserving
paths and mimetypes, then reconcile. Fetch each project's service-role key at
runtime via the Management API using $SUPABASE_ACCESS_TOKEN (keep them in shell
vars only; never echo or commit them). Stream one file at a time (download → verify
size → upload with x-upsert → next) so disk stays tiny. HARD LIMITS: franchise-hub
is read-only (no deletes); no user/project changes (Phase 6); no DDL; no app code.
Reconciliation must be exactly 949 objects / 1,967,306,273 bytes with a path-integrity
check of 0 and 3 spot-checked files hash-identical; any object that fails to copy
must be listed and the count must be 0 to pass. If a download is non-2xx or a size
mismatch, STOP after one retry (don't upload short/corrupt objects). Resolve ambiguity
conservatively and record it in .agent/SUMMARY.md; do not ask questions. When
SUMMARY.md is written and reconciliation passes, run:
  ~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/storage-move finished
If reconciliation can't be made to pass after one retry, write what failed to
.agent/SUMMARY.md and run the same command with 'gates-failed' instead of 'finished'.
EOF

exec claude --model opus --permission-mode acceptEdits "$PROMPT"
