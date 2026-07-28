#!/usr/bin/env bash
# Worker launcher for abs/lys-417-enrichment-worker (LYS-417). T3 = Claude Code / Opus.
# Runs interactive in this pane with the acceptEdits envelope from .claude/settings.json;
# out-of-envelope commands stall and ring rather than proceeding silently.
set -u
cd "$(dirname "$0")/.." || exit 1

read -r -d '' PROMPT <<'EOF'
You are a dispatched worker in an isolated git worktree. Read .agent/SPEC.md in
this directory and execute it end-to-end, exactly as written — it is a complete
dispatch spec (task LYS-417: wire the enrichment pipeline into UI uploads via a
DB job-queue table, Supabase Storage file hand-off, an incremental Railway
worker, and re-enabled upload with per-list progress). Resolve any ambiguity with
the conservative choice and record it in .agent/SUMMARY.md; do not ask questions.

Environment notes for your local end-to-end verification:
- The gitignored .env files are already seeded in this worktree (apps/web/.env and
  packages/enrichment/.env) and point at LOCAL Supabase (127.0.0.1:54421) with real
  provider keys. Do NOT commit them (they are gitignored).
- Provider calls cost real money — keep the e2e sample TINY (a handful of rows;
  use --limit). You do not need full provider coverage to prove the machinery;
  engineer one row to fail so the failed-contact counter is exercised.
- Run local Supabase yourself (supabase start / supabase db reset) to apply your
  new migration. NEVER run supabase db push or link (denied — that would touch a
  remote DB).

Honor the hard stop: never merge, push, rebase, or deploy — stop at the branch.
Ship the Railway deploy config + runbook but DO NOT deploy. When .agent/SUMMARY.md
is written (incl. the deploy runbook and the drafted share-with-client message) and
gates are green, run:
  ~/code/agent-workflow/phase2-kit/bin/announce-done.sh abs/lys-417-enrichment-worker finished
If gates are still red after your one retry, write what failed to .agent/SUMMARY.md
and run the same command with 'gates-failed' instead of 'finished'.
EOF

exec claude --model opus --permission-mode acceptEdits "$PROMPT"
