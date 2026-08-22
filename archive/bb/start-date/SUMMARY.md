# LYS-491 — Franchise Start Date (apps/launch)

## What changed

Added a franchise **Start Date** (the date the franchise agreement was signed),
tracked separately from Expected Opening, throughout the Launch module's
location lifecycle:

- **Migration**: `apps/launch/supabase/platform-migrations/004_launch_locations_start_date.sql`
  — additive, idempotent `ALTER TABLE launch.launch_locations ADD COLUMN IF NOT
  EXISTS start_date date;` (nullable, no default, no backfill) + a
  `COMMENT ON COLUMN` distinguishing it from `expected_opening_date`. Follows
  the `001_launch_schema.sql` house style (banner header, `SET search_path`,
  schema-qualified DDL). No RLS change — file 002's existing policies already
  cover every column on this table.
- `apps/launch/supabase/platform-migrations/APPLY-ORDER.md` — added row 6 for
  the new file to the apply table (ahead of the dev-only demo seed, which
  moved to row 7). **Not applied to any hosted project** — that remains a
  human/orchestrator step.
- `apps/launch/src/lib/launch.ts` — `start_date` (row/DB) and `startDate`
  (UI/input) threaded through `LocationRow`, `Location`, `LocationInput`,
  `rowToLocation`, `inputToColumns`, and `blankInput`.
- Select-column strings updated in all four places to include `start_date`:
  `launch/actions.ts`, `launch/page.tsx`, `launch/[id]/page.tsx`,
  `dashboard/page.tsx`.
- `LocationForm.tsx` — new "Start Date" date input, placed immediately before
  "Expected Opening Date" in the form grid, optional, same styling as the
  Expected Opening input.
- `StoreDetailClient.tsx` — new "Start Date" `DetailRow`, ordered before
  "Expected Opening", using the existing `displayDate` formatter ("—" when
  empty). The `initial` object passed into the edit form now includes
  `startDate`.
- `LaunchClient.tsx` — new "Start Date" Store Summary column placed
  immediately before "Expected Opening": added to `SortKey`, `COLUMNS`, the
  positional `<td>` list in `Row()`, and `compare()` (string-compare, same
  treatment as `opening`). Cells render via `displayDate`.

No dashboard changes beyond syncing its select string — the issue names form,
detail, and Store Summary only. The unused legacy `opening_date` /
`termination_date` columns were left untouched; `start_date` is a new column,
not a repurposing, since "agreement signature date" has distinct semantics
from either.

## Gate results

Ran `./gates.sh` from the worktree root
(`/Users/zachburns/code/.worktrees/bb/start-date`), after first running
`pnpm install` (the worktree had no `node_modules` and no `turbo` binary yet):

```
lint: pass
typecheck: pass
outreach-schema: pass
test: pass
```

All green on the first attempt — no retry needed.

## Local DB verification

**Skipped**, per the spec's "optional" allowance. Docker itself was available
on the machine, but `pnpm db:start` / `supabase start` failed because the
local Supabase CLI state was already occupied by stale, unrelated containers
shared across this machine's Docker daemon (including a mix of `_opener` and
`_abs`-suffixed containers from other projects, all exited but holding CLI
state). Forcing `supabase stop`/`db reset` to clear that risked disrupting
another project's or worktree's in-progress local DB state on a
Docker daemon shared outside this worktree's isolation. Given gates are green
and the migration follows the established house style (mirrors
`001_launch_schema.sql`'s idempotent `ADD COLUMN IF NOT EXISTS` /
`COMMENT ON COLUMN` pattern used elsewhere), that was judged sufficient
without a live local apply.

## Cross-vendor audit finding (Codex) and fix

A Codex cross-vendor audit at VERIFY caught a confirmed major: I had updated
`APPLY-ORDER.md`, but that file is documentation, not something the repo
consumes mechanically. Both scripts that actually shape a local database
hard-code their own migration lists and, before this fix, all three stopped
at `003`:

- `apps/launch/supabase/local/apply_platform_local.sh` (the script `pnpm
  db:platform-local` runs)
- `apps/launch/supabase/dry-run/dry_run.sh`, in **two** places — the initial
  apply list and the later re-apply-for-idempotency-proof list

Consequence if left unfixed: after `pnpm db:reset` (which chains into
`db:platform-local`), a local database would be shaped without
`start_date` while the app's select-column strings request it — `/launch`
would 500 with a missing-column error the moment someone rebuilt their local
DB from scratch.

**Fix applied:** added `apply "platform-migrations/004_launch_locations_start_date.sql"`
to all three hard-coded lists, positioned right after the `003` migration
(the spine backfill) and before the dev-only demo-data seed — the same slot
I gave it in `APPLY-ORDER.md`. On reflection, my original `APPLY-ORDER.md`
edit had placed row 004 *after* the demo-data seed (row 6, demo data; row 7,
004); I corrected that too, moving 004 to row 6 and pushing the demo seed to
row 7, so the doc and both scripts now agree: schema DDL groups with the
other real migrations, ahead of the dev/preview-only seed. Re-ran
`./gates.sh` from the worktree root after the fix — all four gates pass
again (lint, typecheck, outreach-schema, test).

## Assumptions beyond the spec

1. Column shape: `start_date date`, nullable, no default — per spec assumption
   1. Numbered this migration `004`; if a colliding `bb/franchise-id-cleanup`
      migration also claims `004`/`005` at merge time, renumber then.
2. "Adjacent to Expected Opening" is read as strictly *before* it in all three
   surfaces (form grid, detail rows, Store Summary column) — per spec
   assumption 2.
3. In the form grid (2 columns), inserting Start Date before Expected Opening
   shifts "Phone" to its own row (previously paired with Expected Opening).
   This is a cosmetic layout consequence of adding one field to a 2-column
   grid, not a functional change — Phone remains fully editable, just alone on
   its row.
4. Left `opening_date` / `termination_date` (unused legacy columns) untouched
   — per spec assumption 3.
5. No test runner exists in this repo (per AGENTS.md); no tests were added.

## Draft client-facing message

> Hi [client] — we've added a new **Start Date** field to Launch, tracking the
> date each franchise agreement was signed. It's now separate from Expected
> Opening Date everywhere in the tool: on the "Add/Edit Location" form, on each
> store's detail page, and as its own column in the Store Summary table (right
> next to Expected Opening). It's optional — existing stores show "—" until you
> fill it in, and nothing else about your existing data changes. Let us know if
> you'd like it wired into reporting or the dashboard next.
