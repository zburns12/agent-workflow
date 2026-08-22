# Spec: Better Blend / start-date

- Linear issue: https://linear.app/lysten/issue/LYS-491/add-franchise-start-date-throughout-the-location-lifecycle
- Repo: ~/code/betterblend/platform · module: apps/launch · tier: A
- Routing: clarity=high (exact touch list below) blast=med (additive migration in the module's own schema) failure-cost=med → T2, Codex audit at verify
- Branch: agent/bb-start-date
- Worktree root: /Users/zachburns/code/.worktrees/bb/start-date (your cwd is apps/launch inside it)

## Task

Track a franchise **Start Date** — defined as the date the franchise agreement was signed — separately from Expected Opening, throughout the Launch module's location lifecycle: an editable field on the location form (ordered before Expected Opening), a row on location detail, and a Store Summary column adjacent to (before) Expected Opening. Existing locations without a Start Date stay valid and display the module's standard "—" empty state.

## Definition of done

- [ ] New migration `apps/launch/supabase/platform-migrations/004_launch_locations_start_date.sql`: additive, idempotent `ALTER TABLE launch.launch_locations ADD COLUMN IF NOT EXISTS start_date date;` with the house-style banner header (ticket, what it does/doesn't do) and a `COMMENT ON COLUMN` stating "franchise agreement signature date — distinct from expected_opening_date". Follow the style of `001_launch_schema.sql` (search_path, schema-qualified). Nullable, no default, no backfill, no RLS change (table policies already exist).
- [ ] Update `apps/launch/supabase/platform-migrations/APPLY-ORDER.md`'s apply table with the new file. Do NOT apply anything to any hosted Supabase project — hosted application is a human step at review time.
- [ ] `apps/launch/src/lib/launch.ts`: `start_date` / `startDate` added to `LocationRow`, `Location`, `LocationInput`, `rowToLocation`, `inputToColumns`, `blankInput`.
- [ ] The four duplicated select-column strings each include `start_date`: `launch/actions.ts:21`, `launch/page.tsx:36`, `launch/[id]/page.tsx:146`, `dashboard/page.tsx:108`. (This duplication is the most likely thing to miss — check all four.)
- [ ] `LocationForm.tsx`: an editable "Start Date" date input placed BEFORE "Expected Opening Date" in the grid, optional, mirroring the Expected Opening input's style.
- [ ] `StoreDetailClient.tsx`: a "Start Date" DetailRow ordered before Expected Opening (~line 215), using the existing `displayDate` formatting ("—" when empty); the `initial` object passed to the edit form (~lines 84-97) includes it.
- [ ] `LaunchClient.tsx`: a "Start Date" Store Summary column immediately before "Expected Opening" — update `SortKey`, `COLUMNS`, the positional `<td>` list in `Row()`, and `compare()` (same string-compare treatment as `opening`); cells render via `displayDate`.
- [ ] Existing rows (all 25 have no start_date) render "—" everywhere; creating/editing a location with the field blank saves NULL and remains valid.
- [ ] `./gates.sh` passes — run it from the WORKTREE REPO ROOT (`/Users/zachburns/code/.worktrees/bb/start-date`), not from apps/launch.
- [ ] `/Users/zachburns/code/.worktrees/bb/start-date/.agent/SUMMARY.md` written: what changed, gate results, assumptions beyond this spec, and a drafted share-with-client message. That path is the WORKTREE ROOT, spelled absolutely on purpose — your cwd is apps/launch, and a relative `.agent/` lands there where the orchestrator's completion watch never sees it (LYS-493).
- [ ] STOP at the branch. Do not merge, do not push, do not deploy, and NEVER run `supabase db push` / `supabase link` / any DDL against a hosted project.
- [ ] Final step, after everything above: **commit your work to the branch**, then run `~/code/agent-workflow/phase2-kit/bin/announce-done.sh bb/start-date finished` (or `gates-failed` if gates are still red after your one retry). A branch with uncommitted work is not done (LYS-482). Before announcing, confirm both halves yourself: `git log --oneline` shows your commit(s), and the SUMMARY.md path above exists exactly as written.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the conservative judgment call and record it in .agent/SUMMARY.md.
- Follow the repo AGENTS.md and `apps/launch/README.md`'s migration rules (additive-only; "migrate first"). Minimal diff; touch nothing outside apps/launch.
- Package manager is pnpm (never npm/yarn). No new dependencies. No test runner — gates are lint + typecheck.
- Local DB verification (`pnpm --filter @betterblend/launch db:start` + `db:platform-local`) is OPTIONAL — if Docker isn't available, gates green + the migration following house style is sufficient; say which you did in SUMMARY.md.
- The legacy `apps/launch/supabase/migrations/` directory is inert — do NOT add DDL there.
- A parallel task (bb/franchise-id-cleanup) is touching the same form/detail/summary files on another branch; keep your diff minimal so merge conflicts stay trivial. Do not attempt to coordinate with it.
- Do NOT commit `.agent/**` or `.claude/settings.local.json` (they are excluded on purpose).
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop and write what you tried and the remaining failure to .agent/SUMMARY.md.

## Canonical examples

- `apps/launch/supabase/platform-migrations/001_launch_schema.sql` — house migration style (banner, search_path, idempotent DDL, COMMENT ON).
- `apps/launch/src/lib/launch.ts:23-123` — the row/UI/input type triple and mapping functions a new field must thread through.
- `LaunchClient.tsx:29-73` + `:364-392` — SortKey/COLUMNS and the positional `<td>` list that must be edited together; `displayDate` at `:47-52`.
- The existing `expected_opening_date` field end-to-end — the exact pattern to mirror for a nullable date.

## Assumptions (made by the spec-writer — review these first)

1. Column: `start_date date`, nullable, in `launch.launch_locations` → additive-only per the module's migrate-first rule; migration numbered 004 (a parallel task was assigned 005 to avoid collision — if merge order flips, renumber at merge).
2. "Adjacent to Expected Opening" + "order Start Date before Expected Opening as annotated" → the Store Summary column and the form/detail fields all place Start Date immediately BEFORE Expected Opening.
3. The unused legacy columns `opening_date` / `termination_date` on the same table are left untouched — `start_date` is a new column, not a repurposing, because "agreement signature date" has different semantics and repurposing would be non-reversible.
4. No dashboard changes beyond the select-string sync — the issue names form, detail, and Store Summary only.
