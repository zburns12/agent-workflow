# SUMMARY — outreach / fix-migration-history (LYS-215)

## Outcome: DONE — stopped at the branch (not merged, not pushed, no shared DB touched)

Reconciled the broken Prisma migration history using **Option 2 (squash + baseline)**.
The broken migration `20260306203311_add_business_shop_id` referenced the removed
`shops` table / `c.shopId` column (project renamed shop → tenant), which blocked
every `prisma migrate dev` / `migrate deploy`. The team had been on `prisma db push`.

## What changed

- **Deleted** all 19 prior migration folders under `prisma/migrations/`.
- **Added** one squashed baseline: `prisma/migrations/20260721115342_initial_baseline/migration.sql`
  (634 lines), generated directly from the current `prisma/schema.prisma` via
  `prisma migrate diff --from-empty --to-schema-datamodel prisma/schema.prisma --script`.
- **`prisma/migrations/migration_lock.toml`** — left untouched (unchanged in git).
- **`AGENTS.md`** — appended a "Migration History Runbook" section (what was squashed
  and why + the exact `migrate resolve --applied` reconciliation steps for real DBs).
  Note: `CLAUDE.md` is a symlink to `AGENTS.md`, so it reflects the same edit.
- **`schema.prisma`** — NOT modified. Live schema unchanged; this is history-only.

## Verification (all against a disposable local Docker Postgres — never a shared DB)

| Definition-of-done check | Result |
|---|---|
| Exactly one migration (`*_initial_baseline`) in `prisma/migrations/` | ✅ `20260721115342_initial_baseline` |
| `migrate diff --from-migrations prisma/migrations --to-schema-datamodel schema.prisma` | ✅ **"No difference detected."** (baseline reproduces schema exactly) |
| `prisma migrate dev` end-to-end on a FRESH DB (shadow + apply + generate) | ✅ applied baseline, generated client, "Your database is now in sync" |
| `prisma migrate status` on that fresh DB | ✅ "Database schema is up to date!" — zero pending, zero failed |
| `./gates.sh` (lint + typecheck + test) | ✅ **all pass** |

## DB-safety note

No hosted/shared URL was ever used. All migrate operations ran against a throwaway
Docker Postgres (`postgres:16-alpine`, container `outreach-migfix-pg`, port 5544),
which has been **removed**. No `migrate resolve` / `migrate deploy` / `db push` was
run against any shared DB. `DATABASE_URL` was set only inline for the throwaway.

## Commands for Zach — reconcile the REAL DBs (dev → staging → prod)

The existing dev/staging/prod DBs already have this schema (from `db push`). They must
adopt the baseline as already-applied — **do NOT re-run the DDL**. For each DB, in
order, point `DATABASE_URL` at it and run (full version + rationale in `AGENTS.md`):

```bash
# 1. (Optional but recommended) confirm live schema == baseline before touching it.
#    Expect "No difference detected."; if it reports drift, STOP and reconcile first.
prisma migrate diff --from-url "$DATABASE_URL" --to-migrations prisma/migrations \
  --shadow-database-url "<a-throwaway-postgres-url>"

# 2. Record the baseline as applied WITHOUT executing its SQL.
prisma migrate resolve --applied 20260721115342_initial_baseline

# 3. Verify: up to date, zero pending, zero failed.
prisma migrate status
```

> Per repo convention, prod DB changes go through the **Supabase MCP** workflow, not
> `prisma migrate deploy` directly. Run the `migrate resolve --applied` metadata step
> against prod through that same controlled path.

## Assumptions / notes beyond the spec

1. **Confirm the squash approach (spec Assumption 1).** History was squashed rather than
   reconciling all 19 migrations. If you want individual history preserved, that's the
   Option 1 fallback and this needs redoing.
2. **`node_modules` was not installed** in the worktree; ran `npm install` to restore the
   *declared* deps (no new dependencies added) so the project-pinned **Prisma 6.19.2**
   (not npx's default 7.9.0) generated the baseline and so gates could run.
3. **Baseline timestamp** is `20260721115342` (generation time). The exact folder name
   is what `migrate resolve --applied` references above — keep it in sync if regenerated.
4. Prisma prints a deprecation warning about the `package.json#prisma` config block
   (recommends `prisma.config.ts`). Pre-existing, unrelated to this task — left as-is.
