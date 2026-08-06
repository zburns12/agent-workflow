# LYS-451 / LYS-430 — purge references to the two deleted Supabase projects

Branch: `agent/betterblend-purge-dead-project-refs` (stacked on
`chore/bb-agent-repo-hygiene`, PR #4 — see spec assumption 1; rebase onto `main`
once #4 merges).

`franchise-hub` (`muszfnqanwigcmkcefyw`) and `betterblend-launch`
(`bsjzozjzmxaldeiayvvj`) were permanently deleted on 2026-08-05. The repo still
described both as live idle assets and still carried tooling pointed at one of
them. This branch is documentation and dev-tooling only — **no application code,
no hosted database, and no schema on `betterblend-platform` was touched.** No
`supabase` command was run against anything hosted; no database connection of any
kind was opened.

## What changed

**Deleted the dead migration set**

- `apps/launch/supabase/migrations/` — all 6 files
  (`20260602000001_create_launch_locations.sql` …
  `20260716000006_checklist_bullets_and_na.sql`, 1187 lines). This was the
  deleted standalone project's history; it built the five Launch tables in
  `public`, which the app stopped reading at the 2026-07-29 cutover. The
  directory is now gone entirely.

**Rewired local dev so the deletion doesn't silently break it**

- `apps/launch/package.json` — `db:reset` is now
  `supabase db reset && pnpm db:platform-local`. With `migrations/` gone a bare
  reset rebuilds to an empty database; chaining keeps one command producing a
  correct local shape. `db:start` and `db:platform-local` are unchanged.
  Verified the `pnpm db:platform-local` shorthand resolves inside the workspace
  package (it reached the script and hit the script's own "container not
  running" guard, which is the expected result with no local Supabase up).
- `apps/launch/supabase/local/apply_platform_local.sh` — header comments only.
  The old text documented `../migrations/` as what `db:reset` applies and called
  the old project "the rollback floor"; both were false. Kept the block's shape,
  including the "relationship to the other SQL path" comment. **No executable
  logic changed.**
- `apps/launch/supabase/dry-run/dry_run.sh` — one stale header clause
  ("the launch project's own `postgres` database (which holds the
  standalone-project migrations)"). Comment only; no logic changed.

**Corrected the project references**

- `AGENTS.md` (Database conventions) — `betterblend-launch` now reads as deleted
  2026-08-05 (LYS-451), with `drop schema launch cascade;` named as the only
  rollback that remains.
- `AGENTS.md` (Terminology) — `franchise-hub` now reads as deleted 2026-08-05
  (LYS-430) instead of "kept idle … until 2026-08-21".
- `apps/hub/CLAUDE.md:23` — RETIRED → DELETED 2026-08-05. Read the whole file
  first per AGENTS.md; touched only this bullet, none of the module's
  RLS/RBAC/storage conventions.
- `apps/launch/supabase/platform-migrations/APPLY-ORDER.md` — kept the
  historical narrative (it explains why the platform files fold the old
  migrations as they do) and added a dated blockquote in the file's existing
  style marking the project deleted and explicitly not an escape hatch. Also
  corrected the three sentences that asserted the project "stays intact" in the
  present tense. Prose only — no SQL in `platform-migrations/` or
  `platform-seeds/` was touched.
- `data-move/02_user_mapping.sql` — **annotated, not deleted** (spec assumption
  3). Header now marks it a historical record of the LYS-421 user mapping,
  unrunnable since 2026-08-05 because the `fh_src` foreign server's target is
  gone. The SQL is unchanged. No other file under `data-move/` was touched.

## Gate results

`./gates.sh` — **PASS** (`lint: pass`, `typecheck: pass`), first try, no retry
needed.

The worktree had no `node_modules`, so the first run failed with
`turbo: command not found` for both gates. Fixed with
`pnpm install --frozen-lockfile` (no lockfile change, no dependency added), then
gates passed.

**Gates are weak cover here, as the spec warned.** They are lint + typecheck
only, there is no test runner, and nothing in this diff is TypeScript. Green
proves I broke nothing; it does not prove the prose is right. I re-read the full
diff against the checklist line by line, and verified by grep that every
surviving occurrence of either project ref describes it as deleted:

```
AGENTS.md:111                    "was **permanently deleted on 2026-08-05**"
AGENTS.md:134                    "**permanently deleted on 2026-08-05** (LYS-430)"
apps/hub/CLAUDE.md:23            "— DELETED 2026-08-05."
platform-migrations/APPLY-ORDER.md:6  "since deleted — see the note below"
data-move/02_user_mapping.sql:4/12    under the "UNRUNNABLE SINCE 2026-08-05" header
```

No reference implies either project is reachable.

## Assumptions and judgment calls beyond the spec

1. **Widened to `apps/launch/README.md` (not in the spec's checklist).** It
   documented `supabase/migrations/` as a live directory in the *Local setup*
   instructions, told readers `db:reset` re-applies it, and described
   `betterblend-launch` as "retained, idle, as the rollback floor". Left alone,
   the file would have been actively wrong setup guidance the moment this branch
   landed — the exact silent-local-dev-breakage the spec's assumption 2 was
   guarding against. Updated: the setup/reset commands, the "Where the SQL
   lives" table row, and the "never db push" rationale (which had cited
   `migrations/`'s destructive `reset_launch_demo()` — now cites the dev-only
   seed that `db:reset` reseeds instead).
2. **Widened to `AGENTS.md`'s "Required local services" bullet.** Same reason:
   it described the deleted `supabase/migrations/` as an existing hazard to
   never `db push`. Now describes the empty-database reality and the chained
   `db:reset`.
3. **One knowingly-stale line left in place, by constraint.**
   `apps/launch/supabase/platform-migrations/001_launch_schema.sql:34-35` still
   says "any Launch table under `public` — the standalone betterblend-launch
   project keeps its own copies as the rollback floor." That is now false, but
   the spec explicitly bars touching `platform-migrations/` SQL beyond the
   `APPLY-ORDER.md` prose edit, so I left it. It carries no project ref, so it
   passes the DoD grep, and the new APPLY-ORDER.md blockquote covers the same
   ground for anyone reading the directory. **Flagged for Zach:** a one-line
   comment fix in that file would close it.
4. **`apps/launch/supabase/seeds/new_store_onboarding_checklist.sql` left
   alone**, per spec assumption 5 — out of scope, and not a reference to a
   deleted project.
5. **`.agent/SUMMARY.md` is gitignored** (`.gitignore:31`, from the
   `chore/bb-agent-repo-hygiene` base commit), so this file is intentionally not
   part of the commit.
6. **`apps/hub/supabase/migrations/`** (the *Library* module's legacy
   franchise-hub history, 001–015) was **not** deleted. The spec scoped the
   deletion to `apps/launch/`, and `apps/hub/CLAUDE.md:93` already describes that
   set as provenance-only with "do NOT apply these anywhere" — it does not imply
   the project is reachable. **Flagged for Zach:** if the intent is to purge all
   dead-project migration history, that directory is the symmetric follow-up.

## Stopped at the branch

Committed to `agent/betterblend-purge-dead-project-refs`. Not merged, not pushed
to main, not deployed.

## Drafted share-with-client message

> Quick housekeeping note on the Better Blend platform: we've retired the last
> two old databases left over from consolidating Launch and Library onto the
> single platform database. Both had been sitting idle as a safety net since the
> move, and that net is no longer needed — everything has been running cleanly on
> the platform database for over a week. We've cleaned up the internal
> documentation to match. **Nothing changes for your team — no downtime, no
> difference in how anyone uses the tools.**
