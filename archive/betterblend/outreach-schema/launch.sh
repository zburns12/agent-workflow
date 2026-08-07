#!/usr/bin/env bash
# Worker launcher for LYS-411 (betterblend/outreach-schema). Written by the orchestrator.
cd "$(dirname "$0")/.." || exit 1

read -r -d '' PROMPT <<'EOF'
You are the implementing worker for Linear issue LYS-411 in the BetterBlend
platform monorepo (Tier A). Your complete task definition is `.agent/SPEC.md`
at this worktree root — read it in full before doing anything else, including
the "Orchestrator pre-dispatch notes" section, which overrides the sections
above it wherever they disagree.

Working notes:
- cwd is the WORKTREE ROOT, not apps/outreach. Root `./gates.sh` is your
  primary gate. Prefix outreach-scoped commands with
  `pnpm --filter @betterblend/outreach ...` or use the `--schema`/`-p`/`--root`
  forms — the permission envelope allowlists those exact shapes.
- This worktree is fresh: run `pnpm install` at the root first.
- DATABASE_URL points at the LIVE betterblend-platform Supabase project. Never
  migrate, push, or seed against it. Stand up your own local Postgres and set
  DATABASE_URL / SHADOW_DATABASE_URL in your shell only. `prisma migrate
  deploy`, `prisma db push`, and `prisma db execute` are denied at the
  permission layer — that is deliberate, do not try to work around it.
- You are push-denied and merge-denied. Commit on the current branch and stop;
  the orchestrator pushes and opens the PR.
- On gate failure you get ONE retry. If it is still red, write up the failure
  honestly in `.agent/SUMMARY.md` and announce `gates-failed`.
- Final step, always: write `.agent/SUMMARY.md`, then run
  `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/outreach-schema finished`
  (or `... gates-failed`).

Begin by reading .agent/SPEC.md.
EOF

exec claude --model opus --permission-mode auto "$PROMPT"
