# Spec: outreach / fix-migration-history

- Linear issue: https://linear.app/lysten/issue/LYS-215/fix-broken-prisma-migration-history-shops-table-reference
- Repo: ~/code/outreach-saas · module: repo root · tier: A
- Routing: clarity=high blast=high failure-cost=high → **T3 + Codex review** (data-migration path forces full review)
- Branch: agent/outreach-fix-migration-history
- Requesting customer: platform / internal infra (not a single-customer deliverable). Unblocks the LYS-385 Template epic for Better Blend.

## Task

`prisma migrate dev` is broken in this repo: the migration
`20260306203311_add_business_shop_id` references a `shops` table and
`c.shopId` column that no longer exist (the project renamed shop → tenant).
Replaying it against a shadow DB fails, so no `prisma migrate dev` /
`prisma migrate deploy` runs work — the team has survived on `prisma db push`,
and all prior migrations show as "not yet applied" in `prisma migrate status`.
Reconcile the history so the migration workflow is healthy again, using
**Option 2 — squash + baseline**: delete `prisma/migrations/*`, regenerate a
single clean baseline migration from the CURRENT `prisma/schema.prisma`
against a throwaway/shadow DB, and produce a documented runbook for marking
that baseline `--applied` on the existing dev/staging/prod databases. The
live schema must not change — the baseline must reproduce current
`schema.prisma` byte-for-byte.

## Definition of done

- [ ] `prisma/migrations/` contains exactly one migration (`*_initial_baseline`)
      whose SQL, when applied to an empty DB, yields a schema identical to the
      current `prisma/schema.prisma` — verified with
      `npx prisma migrate diff --from-migrations prisma/migrations --to-schema-datamodel prisma/schema.prisma` reporting **no difference**.
- [ ] `npx prisma migrate dev` runs end-to-end against a FRESH/shadow DB
      (creates shadow, applies baseline, regenerates client) with zero errors.
- [ ] `npx prisma migrate status` against that fresh DB reports zero pending,
      zero failed.
- [ ] A runbook is committed (append to `AGENTS.md` — note `CLAUDE.md` is a
      symlink, edit `AGENTS.md`) documenting: what was squashed and why, and the
      exact `prisma migrate resolve --applied <initial_baseline>` step Zach runs
      against each real DB (dev → staging → prod) to adopt the baseline WITHOUT
      re-running DDL. This runbook is the hand-off; the worker does not execute it.
- [ ] `./gates.sh` passes in the worktree.
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, the exact
      commands for Zach to reconcile real DBs, and any assumptions beyond this spec.
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy,
      do not run `migrate resolve`/`migrate deploy`/`db push` against any shared DB.

## Constraints

- **DB safety is the top constraint.** Operate ONLY against a local, disposable
  Postgres or Prisma's auto-created shadow DB. NEVER point `DATABASE_URL` (or
  `migrate resolve`/`migrate deploy`) at shared dev, staging, or production.
  If no local Postgres is available, spin up a throwaway (e.g. a local docker
  Postgres or a temp DB) and use it for `migrate dev`; do not reach for a hosted URL.
- The live schema must NOT change. This is a history-reconciliation, not a
  schema migration — output diff against `schema.prisma` must be empty.
- This task is the **explicit exception** to AGENTS.md "Do NOT hand-edit
  `prisma/migrations/*`" and "do NOT touch data-migration code" — it is
  authorized here and forces full review (already T3 + Codex).
- Do NOT add dependencies. Do NOT modify application code, schema fields, or
  anything outside `prisma/migrations/`, `schema.prisma` comments (only if
  needed), and the `AGENTS.md` runbook note.
- Complete in a single pass. Make the conservative call and record it in
  `.agent/SUMMARY.md`. If gates fail: fix from the output, retry ONCE, else
  stop and write what you tried + remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `prisma/migrations/20260421000000_today_redesign/migration.sql` — the last
  hand-managed migration; shows the db-push + resolve pattern the team used and
  the SQL style to match.
- `prisma/migrations/migration_lock.toml` — provider lock; keep it (do not
  commit changes to it per `.gitignore` rules — leave as-is).
- `prisma/schema.prisma` — the single source of truth the baseline must reproduce.

## Assumptions (made by the spec-writer — review these first)

1. **Fix approach: Option 2 (squash + baseline)** over Option 1 (reconcile each
   of 11 migrations) → chose squash because the repo has been on `db push`, so
   preserving individual historical migration steps has no operational value, and
   a single baseline is the cleanest future `migrate deploy` path. *This is the
   one assumption to confirm at diff review — Option 1 is the fallback if you want
   history preserved.*
2. **Worker does NOT touch real DBs** → the `migrate resolve --applied` step
   against dev/staging/prod is delivered as a runbook for Zach, not executed,
   because those are shared/prod DBs and outside the branch-only Tier-A boundary.
3. **No client-facing message** → LYS-215 is internal infra with no Better Blend
   deliverable, so `.agent/SUMMARY.md` carries the Zach-facing reconcile runbook
   instead of a share-with-client draft.
4. **Baseline named `initial_baseline`** per the issue's Option 2 wording; single
   migration folder timestamped at generation.
