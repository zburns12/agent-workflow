# Spec: Better Blend / launch-schema-ddl

- Linear issue: https://linear.app/lysten/issue/LYS-422 (folds in LYS-402)
- Repo: ~/code/betterblend/platform · module: apps/launch · tier: A
- Routing: clarity=high blast=low failure-cost=high → **T3**
- Branch: `agent/betterblend-launch-schema-ddl`

## Task

Author — and prove by local dry-run — the `launch` Postgres schema that will
host the Launch module inside `betterblend-platform` (ref
`herahfrfgdstijhduaqf`), replacing the standalone `betterblend-launch`
project (ref `bsjzozjzmxaldeiayvvj`). Produce a numbered, de-fanged
migration set that creates `schema launch` with all five Launch tables in
their **final** shape (folding `apps/launch/supabase/migrations/001`
through `006`), adds the missing `location_id` FK from `launch.launch_locations`
to `public.locations(id)`, and separates schema DDL from demo reseed so no
migration can ever wipe data (this is LYS-402, folded in).

**This unit authors and dry-runs only.** Applying anything to a hosted
Supabase project is an orchestrator checkpoint, not your step. Do not touch
`betterblend-launch` or `betterblend-platform`. Repointing the app is a
separate follow-on unit.

Live-state recon is already done — trust these numbers, do not re-derive
them (you have no hosted DB access and don't need it):

| Table | Live rows | Origin |
|---|---|---|
| `launch_locations` | 25 | seed; zero rows ever edited |
| `checklists` | 3 | seed + imported real BB onboarding checklist |
| `checklist_items` | 70 | as above |
| `location_checklists` | 4 | 3 seed + 1 dev artifact (2026-07-16) |
| `location_checklist_completions` | 6 | all at seed timestamp |
| `auth.users` | 0 | identity is the platform's; access is service-role |

Because the data is entirely seed-derived, the target is **rebuild + reseed**,
not a row-by-row data copy.

## Definition of done

- [ ] `apps/launch/supabase/platform-migrations/` exists, mirroring the
      structure of `apps/hub/supabase/platform-migrations/`, containing
      numbered `.sql` files plus an `APPLY-ORDER.md` that explains each
      file, its dependency rationale, and which source migrations it folds in.
- [ ] `create schema launch` plus all five tables in final shape:
      - `launch_locations` — all columns from 001, including the `type` and
        `lifecycle_stage` CHECK constraints and the `updated_at` trigger
      - `checklists`, `checklist_items` — including `phase`, `owner`,
        `detail` (from 005) and `parent_id` self-reference + its index
        (from 006)
      - `location_checklists`
      - `location_checklist_completions` — including `status text not null
        default 'done' check (status in ('done','not_applicable'))` (from 006)
      - Column comments from 006 preserved.
- [ ] **The new FK:** `launch_locations.location_id uuid null references
      public.locations(id)`. Nullable, `on delete set null`. This is the
      opening-day handoff the ticket is really about.
- [ ] Backfill encoded **deterministically** from the table below — do not
      write fuzzy/similarity matching. 11 rows get an FK; 13 stay null.
- [ ] `MAPPING-REPORT.md` in the same directory listing all 25 launch
      locations, the matched `public.locations` name or the reason for null
      (ambiguous / no operating store / in-development / archived), for
      Zach's review.
- [ ] **LYS-402 satisfied:**
      - No file in `platform-migrations/` calls `reset_launch_demo()`.
      - Schema DDL contains only additive, idempotent statements.
      - Demo data lives in a clearly-named dev-only seed, not a migration.
      - Real/prod content (the imported onboarding checklist) is a separate
        non-destructive, idempotent seed — follow the existing
        `apps/launch/supabase/seeds/new_store_onboarding_checklist.sql`.
      - `reset_launch_demo()`, if carried over at all, is guarded so it
        cannot execute against a non-local database (LYS-402 item 5).
      - `apps/launch/README.md` documents the manual migration process and
        the rule: migrate the DB before/with any deploy that depends on it.
- [ ] **Dry-run proof, pasted into `.agent/SUMMARY.md`:** against a LOCAL
      Supabase (`pnpm --filter @betterblend/launch db:start`), stand up a
      minimal `public.organizations`/`public.locations` stub, apply the
      `platform-migrations/` files in order, run the seeds, then show:
      - per-table row counts after seeding
      - `select count(*) from launch.launch_locations where location_id is not null` = 11
      - one real join returning a row: a launch location and its operating
        location name
      - re-applying the DDL files is a no-op (idempotency)
- [ ] `./gates.sh` passes from the repo root.
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, dry-run
      output, assumptions encountered beyond this spec.
- [ ] STOP at the branch. Do not merge, do not push, do not deploy, and do
      not apply SQL to any hosted Supabase project.

### The deterministic FK backfill

Match on `launch_locations.center_name` → `public.locations.name`.
`public.locations` has only `id, organization_id, name, address, created_at`
— there is no city/state column, so do not attempt geographic matching.

Get an FK (11):

| `center_name` | `public.locations.name` |
|---|---|
| Better Blend - Anderson | Anderson |
| Better Blend - Clifton | Clifton |
| Better Blend - Downtown Cincinnati | Downtown Cincinnati |
| Better Blend - Florence | Florence |
| Better Blend - Hebron | Hebron |
| Better Blend - Highland Heights | Highland Heights |
| Better Blend - Independence | Independence |
| Better Blend - Loveland | Loveland |
| Better Blend - Mason | Mason |
| Better Blend - Xavier | Xavier |
| Better Blend - Sparkhaus | SparkHaus Covington |

Stay null (14 rows, reason required in the report):

- **Ambiguous, needs Zach — leave null, do not guess:**
  `Better Blend - Centerville` (city Dayton; candidate `Dayton`, but
  Centerville and Dayton are distinct municipalities) ·
  `Better Blend - Lexington #1` (two candidates: `Lexington - Nicholasville
  Road`, `Lexington - Richmond Road`)
- **In development, no operating store yet:** Blue Ash · Erlanger · Mason West
- **Archived:** Dent · Fairfield · Milford · Reading
- **Active in Launch but no matching operating location:** Elite (Batavia) ·
  Factory 52 (Norwood) · Newport · Oakley · St. Elizabeth (Edgewood)

Write the mapping as an explicit `update ... from (values ...)` keyed on
`center_name`, so it is reviewable line-by-line and fails loudly if a name
doesn't resolve.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the
  conservative judgment call and record it in `.agent/SUMMARY.md`.
- Follow `AGENTS.md`, including its new **Database conventions** section.
  Minimal diff: touch nothing unrelated.
- Do NOT create a new Supabase project, and do NOT duplicate
  org/location/user tables into the `launch` schema. The spine stays in
  `public`; `launch` references it.
- Do NOT write to or modify `public`. Adding an FK **from** a `launch` table
  **to** `public.locations(id)` is expected and allowed; creating or altering
  anything in `public` is not. The local dry-run stub of
  `public.organizations`/`public.locations` is local-only scaffolding and must
  live in the dry-run script, NOT in `platform-migrations/`.
- Do NOT use supabase-js resource embeds that cross schemas — they fail with
  PGRST200 at runtime while linting and typechecking clean. This is what
  broke the Library read layer in LYS-429. Not directly in scope here, but if
  you touch any read path, use the batched pattern in
  `apps/hub/src/lib/spine.ts`.
- Do NOT `supabase db push`, `supabase link`, or `supabase db reset` against
  any hosted project. Local Supabase only.
- Do NOT add a test runner (this repo deliberately has none).
- Do NOT add dependencies without flagging prominently.
- The exposed-schemas setting (adding `launch` to the platform project's
  PostgREST exposed schemas) is a project config flag applied at the
  orchestrator checkpoint — note it in `APPLY-ORDER.md`, keep it out of `.sql`.
- If gates fail: fix from the failure output, retry ONCE. If still failing,
  stop and write what you tried and the remaining failure to
  `.agent/SUMMARY.md`.

## Canonical examples

- `apps/hub/supabase/platform-migrations/` (all files + `APPLY-ORDER.md`) —
  **the** pattern to imitate: numbered dependency-ordered files, a table
  mapping each file to the source migrations it folds in, an explicit note on
  what is deliberately NOT created, and the exposed-schemas callout.
- `apps/hub/supabase/platform-migrations/005_library_schema.sql` — how a
  module schema is created and how its tables FK the spine in `public`.
- `apps/launch/supabase/migrations/20260716000006_checklist_bullets_and_na.sql`
  — final column shapes for `checklist_items.parent_id` and
  `location_checklist_completions.status`, the column comments to preserve,
  and the model for a non-destructive migration (it redefines
  `reset_launch_demo()` but deliberately never calls it).
- `apps/launch/supabase/seeds/new_store_onboarding_checklist.sql` — the
  non-destructive idempotent seed pattern for real content.
- `apps/launch/supabase/migrations/20260602000001_create_launch_locations.sql`
  — original `launch_locations` shape, CHECK constraints, `updated_at` trigger.

## Assumptions (made by the spec-writer — review these first)

1. **Data is disposable seed → rebuild+reseed, not a data copy.** Verified
   against the live DB: zero `launch_locations` rows have `updated_at >
   created_at`, all 25 share the seed timestamp, and all 6 completions are at
   the seed timestamp. Chose rebuild because it is simpler and reversible
   (the old project stays intact as the rollback floor).
2. **The single genuine `location_checklists` row from 2026-07-16 17:56 is
   not preserved.** It dates to the LYS-378 checklist work and is almost
   certainly a dev/demo assignment. If Zach says it was a real client demo
   assignment, it is one INSERT to recreate.
3. **RLS: enabled on all five `launch` tables, with policies modeled on the
   `library` schema's role-tier approach.** Today Launch has one permissive
   `authenticated` policy and reaches the DB only via service role (which
   bypasses RLS). Chose to enable RLS with real policies rather than carry the
   permissive placeholder forward, because the module is moving into the
   project that holds every other module's data — a permissive policy there is
   a much bigger deal than on an isolated project. Service-role access keeps
   working either way. The original migration's own TODO asks for this.
4. **Ambiguous FK matches left null rather than guessed** (Centerville,
   Lexington #1). The ticket explicitly says to leave the rest null with a
   mapping report rather than guessing.
5. **`checklists` and `checklist_items` are reseeded from the committed
   seeds**, treating the imported onboarding checklist as the source of
   truth rather than dumping live rows — the live rows came from those seeds.
6. **No app repointing in this unit.** The ticket's step 3 (env vars, schema
   references, role-gating) is a separate follow-on so this unit stays
   reviewable and the cutover is a distinct, revertable event.
7. **Migration 006 has never been applied to any hosted DB** (confirmed:
   live `checklist_items` has no `parent_id`), so its changes are folded into
   the target schema as if original rather than as an alter-after-create.
