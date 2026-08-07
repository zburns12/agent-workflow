#!/usr/bin/env bash
# Worker launcher for LYS-412 (betterblend/outreach-auth-adapter). Written by the orchestrator.
cd "$(dirname "$0")/.." || exit 1

read -r -d '' PROMPT <<'EOF'
You are the implementing worker for Linear issue LYS-412 in the BetterBlend
platform monorepo (Tier A). Your complete task definition is `.agent/SPEC.md`
at this worktree root — read it in full before doing anything else.

This is a security-sensitive auth change. The IDOR guard described in the
spec's Build section step 3 is the point of the ticket; getting the order of
operations wrong there is the failure mode that matters most.

Working notes:
- cwd is the WORKTREE ROOT, not apps/outreach. Root `./gates.sh` is your
  primary gate and now has four gates, including `outreach-schema`.
- This worktree is fresh: run `pnpm install` at the root first.
- apps/outreach does NOT currently compile — 408 pre-existing tsc errors from
  LYS-411, by design. Read the spec's "Scope boundary" section before you plan
  anything. Do not try to fix them.
- DATABASE_URL points at the LIVE betterblend-platform Supabase project, which
  serves real users right now. Never migrate, push, or seed against it. Stand
  up your own local instance. Several destructive commands are denied at the
  permission layer — that is deliberate, do not work around it.
- If Prisma reports P4002, do NOT apply the fix it suggests. See the spec's
  Constraints section; it would propose dropping every platform table.
- There is no CI on this repo. `./gates.sh` is the only gate that will ever
  run on this change. Preview deploys cannot be logged into, so they prove
  nothing about auth — verify locally.
- You are push-denied and merge-denied. Commit on the current branch and stop;
  the orchestrator pushes and opens the PR.
- On gate failure you get ONE retry. If it is still red, write up the failure
  honestly in `.agent/SUMMARY.md` and announce `gates-failed`.
- Final step, always: write `.agent/SUMMARY.md`, then run
  `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/outreach-auth-adapter finished`
  (or `... gates-failed`).

Begin by reading .agent/SPEC.md.
EOF

exec claude --model opus --permission-mode auto "$PROMPT"
