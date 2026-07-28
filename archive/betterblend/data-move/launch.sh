#!/usr/bin/env bash
# Worker launcher for betterblend/data-move (LYS-427, Phase 2). T3 = Claude Code / Opus.
set -u
cd "$(dirname "$0")/.." || exit 1

read -r -d '' PROMPT <<'EOF'
You are a dispatched worker in an isolated git worktree. Read .agent/SPEC.md and
execute it end-to-end (LYS-427 / Phase 2 of LYS-421): copy the spine + Library
content from franchise-hub into betterblend-platform via postgres_fdw, re-keying
content attribution to Zach's platform profile id, then reconcile against the
baseline and drop the fdw link. Run all SQL on the PLATFORM project via the
Management API ($SUPABASE_ACCESS_TOKEN). The franchise-hub DB password is in the
file at $FH_DB_PW_FILE (it contains a `$` — inject it into the user-mapping DDL
with jq --arg, never a double-quoted shell string; never echo it). HARD LIMITS:
franchise-hub is READ-ONLY (fdw SELECT only); do NOT move storage files (Phase 3);
do NOT delete users or pause any project (Phase 6); do NOT change the platform DDL.
If postgres_fdw can't be enabled or can't connect, STOP and report — do not
improvise another method. Reconciliation must match the baseline exactly; on any
mismatch, stop and report the delta (reversal = TRUNCATE the copied tables, which
were empty). Resolve ambiguity conservatively and record it in .agent/SUMMARY.md;
do not ask questions. When SUMMARY.md is written, reconciliation matches, and the
fdw link is dropped, run:
  ~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/data-move finished
If reconciliation can't be made to match after one retry, write what failed to
.agent/SUMMARY.md and run the same command with 'gates-failed' instead of 'finished'.
EOF

exec claude --model opus --permission-mode acceptEdits "$PROMPT"
