# SUMMARY — betterblend / launch-schema-ddl (LYS-422, folds in LYS-402)

Branch: `agent/betterblend-launch-schema-ddl` · **stopped at the branch — not
merged, not pushed, not deployed.** No SQL was applied to `betterblend-launch` or
`betterblend-platform`. No `supabase link`, no `supabase db push`, no
`supabase db reset` against anything hosted. The only database touched was a
throwaway scratch database on the local Supabase instance.

---

## What changed

| File | |
|---|---|
| `apps/launch/supabase/platform-migrations/001_launch_schema.sql` | new — `create schema launch` + all five tables in final shape |
| `apps/launch/supabase/platform-migrations/002_launch_policies.sql` | new — role-gated RLS, replacing the permissive placeholder |
| `apps/launch/supabase/platform-migrations/003_launch_locations_spine_backfill.sql` | new — the 11-row deterministic FK backfill |
| `apps/launch/supabase/platform-migrations/APPLY-ORDER.md` | new — order, dependency rationale, folded-in sources, exposed-schemas callout |
| `apps/launch/supabase/platform-migrations/MAPPING-REPORT.md` | new — all 25 rows, matched name or null reason, for review |
| `apps/launch/supabase/platform-seeds/001_launch_locations.sql` | new — 25 real directory rows (idempotent) |
| `apps/launch/supabase/platform-seeds/002_new_store_onboarding_checklist.sql` | new — real onboarding checklist, verbatim port + schema qualification |
| `apps/launch/supabase/platform-seeds/003_dev_only_demo_data.sql` | new — ⚠ dev-only demo data + de-fanged `reset_launch_demo()` |
| `apps/launch/supabase/dry-run/00_public_spine_stub.sql` | new — local-only `public` spine stub |
| `apps/launch/supabase/dry-run/dry_run.sh` | new — the dry-run harness (9 proofs) |
| `apps/launch/README.md` | modified — manual migration process + migrate-before-deploy rule (+51 lines, nothing removed) |

Nothing else was touched. `apps/launch/supabase/migrations/` and
`apps/launch/supabase/seeds/` are unchanged — they still drive local dev and the
standalone project, which remains the rollback floor. No app code, no auth code,
no dependencies added.

### Schema shape

`launch.launch_locations` · `launch.checklists` · `launch.checklist_items` ·
`launch.location_checklists` · `launch.location_checklist_completions`, each in
the final state after folding source migrations 001/004/005/006:

- `launch_locations` — all 001 columns, both CHECK constraints, the `updated_at`
  trigger (via `launch.set_updated_at()`)
- `checklist_items` — `phase` / `owner` / `detail` (005) + `parent_id`
  self-reference and its index (006)
- `location_checklist_completions` — `status text not null default 'done' check
  (status in ('done','not_applicable'))` (006)
- 006's column and table comments preserved verbatim
- `launch.explode_checklist_item_details()` ported verbatim, re-qualified

**The new FK:** `launch_locations.location_id uuid null references
public.locations(id) on delete set null`, plus an index and a comment
distinguishing it from `location_checklists.location_id` (which points at the
module's own store table — same column name, different target).

Nothing is created in `public`. No spine table is duplicated into `launch`.

---

## Gate results

```
── gate: lint ──
PASS
── gate: typecheck ──
PASS

── gates summary ──
lint: pass
typecheck: pass
```

`./gates.sh` from the repo root, first run, no retries. (No test gate is
configured in this repo — deliberate, per AGENTS.md.)

---

## Dry-run proof

`pnpm --filter @betterblend/launch db:start`, then
`apps/launch/supabase/dry-run/dry_run.sh`. The harness creates a scratch database
(`launch_platform_dryrun`) on the local `supabase_db_opener` container, stubs the
`public` spine, applies `platform-migrations/` + `platform-seeds/` in
APPLY-ORDER, and asserts. Exit code 0.

### Apply, in order

```
══ 0. fresh scratch database ═════════════════════════════════
   created launch_platform_dryrun on supabase_db_opener

══ 1. local-only stub of the platform spine in public ════════
── apply: dry-run/00_public_spine_stub.sql ──
   ok

══ 2. platform-migrations + platform-seeds, in APPLY-ORDER ═══
── apply: platform-migrations/001_launch_schema.sql ──
   ok
── apply: platform-migrations/002_launch_policies.sql ──
   ok
── apply: platform-seeds/001_launch_locations.sql ──
   ok
── apply: platform-seeds/002_new_store_onboarding_checklist.sql ──
   ok
── apply: platform-migrations/003_launch_locations_spine_backfill.sql ──
NOTICE:  launch_locations linked to the spine: 11 of 25 (expected at least 11 — the 11 mapped rows).
   ok
── apply: platform-seeds/003_dev_only_demo_data.sql ──
   ok
```

### Per-table row counts after seeding

```
            table_name             | count
-----------------------------------+-------
 checklist_items (bullets)         |   151
 checklist_items (top-level steps) |    70
 checklist_items (total)           |   221
 checklists                        |     3
 launch_locations                  |    25
 location_checklist_completions    |    12
 location_checklists               |     4
(7 rows)
```

Cross-check against the live `betterblend-launch` numbers in the spec:
`launch_locations` 25 = 25 ✅ · `checklists` 3 = 3 ✅ · `location_checklists`
4 = 4 ✅ · `checklist_items` **70 top-level steps = the live 70** ✅ (live has
never had migration 006 applied, so its 70 rows are un-exploded; here the same 70
authored steps have additionally been split into 151 bullet children, which is
006's intended final shape — see Assumptions §4). `location_checklist_completions`
12 vs live 6 — also 006: the live 6 predate the onboarding-checklist demo
progress that 006's seed adds (Assumptions §5).

### Spine links == 11

```
 linked_to_spine
-----------------
              11
(1 row)

NOTICE:  PASS: exactly 11 launch_locations rows are linked to public.locations
```

### A real cross-schema join returning rows

```
            launch_store            | lifecycle_stage | operating_location  | organization
------------------------------------+-----------------+---------------------+--------------
 Better Blend - Anderson            | Active          | Anderson            | Better Blend
 Better Blend - Clifton             | Active          | Clifton             | Better Blend
 Better Blend - Downtown Cincinnati | Active          | Downtown Cincinnati | Better Blend
 Better Blend - Florence            | Active          | Florence            | Better Blend
 Better Blend - Hebron              | Active          | Hebron              | Better Blend
 Better Blend - Highland Heights    | Active          | Highland Heights    | Better Blend
 Better Blend - Independence        | Active          | Independence        | Better Blend
 Better Blend - Loveland            | Active          | Loveland            | Better Blend
 Better Blend - Mason               | Active          | Mason               | Better Blend
 Better Blend - Sparkhaus           | Active          | SparkHaus Covington | Better Blend
 Better Blend - Xavier              | Active          | Xavier              | Better Blend
(11 rows)
```

`launch.launch_locations` → `public.locations` → `public.organizations`, one
query, across schemas.

### The 14 unlinked rows

```
         center_name          | lifecycle_stage |    city    |  state
------------------------------+-----------------+------------+----------
 Better Blend - Centerville   | Active          | Dayton     | Ohio
 Better Blend - Elite         | Active          | Batavia    | Ohio
 Better Blend - Factory 52    | Active          | Norwood    | Ohio
 Better Blend - Lexington #1  | Active          | Lexington  | Kentucky
 Better Blend - Newport       | Active          | Newport    | Kentucky
 Better Blend - Oakley        | Active          | Cincinnati | Ohio
 Better Blend - St. Elizabeth | Active          | Edgewood   | Kentucky
 Better Blend - Dent          | Archived        | Cincinnati | Ohio
 Better Blend - Fairfield     | Archived        | Fairfield  | Ohio
 Better Blend - Milford       | Archived        | Milford    | Ohio
 Better Blend - Reading       | Archived        | Reading    | Ohio
 Better Blend - Blue Ash      | In Development  | Blue Ash   | Ohio
 Better Blend - Erlanger      | In Development  | Erlanger   | Kentucky
 Better Blend - Mason West    | In Development  | Mason      | Ohio
(14 rows)
```

Reasons for each are in `platform-migrations/MAPPING-REPORT.md`. The stub spine
deliberately contains `Dayton`, `Lexington - Nicholasville Road`, and
`Lexington - Richmond Road` so the dry-run reproduces the real ambiguity rather
than a convenient absence — and the backfill still leaves both rows null.

### Re-applying is a no-op (idempotency)

All three DDL files and all three seeds re-applied on top of themselves; state
diffed before vs after:

```
state before re-apply vs after:
checklist_items|221
checklists|3
completions|12
indexes|11
launch_locations|25
linked|11
location_checklists|4
policies|10
tables|5
PASS: re-apply changed nothing (idempotent)
```

(Identical before and after — `diff` produced no output.)

### LYS-402 assertions

```
══ 8. PROOF: reset_launch_demo() refuses without opt-in ══════
NOTICE:  PASS: guard held — launch.reset_launch_demo() is disabled in this session

══ 9. PROOF: no platform-migrations file can wipe data ═══════
PASS: no reset_launch_demo() call, no DELETE, no TRUNCATE, no DROP TABLE
      of a real table anywhere in platform-migrations/*.sql
```

Step 9 strips SQL comments before grepping — the files discuss `DELETE` and
`reset_launch_demo()` at length in prose; what it asserts is that no *executable*
statement does either.

---

## Assumptions and judgment calls beyond the spec

Made without asking, per the single-pass constraint. Flagging each because they
are the reviewable decisions.

1. **`reset_launch_demo()` carried over, but de-fanged twice over.** The spec
   said "if carried over at all, guarded so it cannot execute against a non-local
   database." There is no reliable way for SQL to know it is on a hosted Supabase
   project (IP, database name, and role list all look the same locally and
   hosted), so a *detection*-based guard would be security theatre. Instead:
   (a) it refuses unless the session explicitly opts in with
   `set launch.allow_destructive_reset = 'i-know-this-is-local';` — nothing in
   the app, in a migration, or reachable through PostgREST can set that; and
   (b) its blast radius is cut to the two **demo** checklists. It no longer
   deletes `launch_locations` and no longer deletes the real onboarding
   checklist, so even deliberate misuse cannot destroy real content. It is also
   revoked from `PUBLIC` and granted to no API role, so `rpc/reset_launch_demo`
   404s.

   **Consequence for the follow-on unit:** the app's "Reset demo data" control
   (`supabase.rpc("reset_launch_demo")`, `src/app/(app)/launch/actions.ts:128`)
   will not work against the platform project. It must be removed or re-scoped
   when the app is repointed. Called out in `APPLY-ORDER.md` too.

2. **RLS policies use `public.get_user_role()` / `public.role_tier()`, not
   `public.user_roles`.** Spec assumption 3 said "modeled on the `library`
   schema's role-tier approach", which is these helpers. `public.user_roles`
   (`tool = 'launch'`) is the semantically sharper gate for a platform module,
   but **its DDL does not exist anywhere in this repo** — only TypeScript that
   reads it — so a policy written against it could not be verified before apply
   and could fail at the checkpoint on a column-type mismatch. The helpers are
   defined in-repo (`apps/hub/supabase/platform-migrations/003_rls_helpers.sql`)
   and were applied to the platform at the LYS-421 checkpoint. Tightening to
   per-tool roles is a stated follow-on. File 002 also has a pre-flight check
   that aborts with an explicit message if the helpers are absent.

3. **Read policies are not org-scoped, because no Launch table has
   `organization_id`** — and this unit does not invent one (AGENTS.md forbids
   duplicating spine columns into a module, and the ticket scope is placement +
   the spine FK). Better Blend is the only organization today. **If a second
   organization is ever onboarded, the SELECT policies must be revisited before
   Launch data is exposed to it.** Stated in the file and in `APPLY-ORDER.md`.

4. **Reseeding produces 221 `checklist_items`, not the live 70.** The live 70 are
   the authored top-level steps *before* migration 006's bullet explode (006 has
   never been applied to any hosted DB — spec assumption 7). The target seeds the
   same 70 authored steps and then explodes them into 151 bullet children, which
   is 006's intended final shape. Verified: top-level step count is exactly 70.

5. **`location_checklist_completions` is 12, not the live 6.** Same cause: the
   extra 6 are the sample progress that 006's demo seed adds against the
   onboarding checklist. All 12 are demo progress. The live 6 are not preserved —
   consistent with spec assumptions 1 and 2, which treat the data as
   seed-derived and disposable.

6. **`anon` is NOT granted on the `launch` schema**, unlike the `library` schema
   (which grants `anon, authenticated, service_role`). Launch has no anonymous
   surface. Tighter, and RLS would block `anon` regardless — but it is a
   deliberate divergence from the canonical example, so: noted.

7. **Seeds live in `platform-seeds/`, a sibling of `platform-migrations/`, not
   inside it.** The DoD requires "no file in `platform-migrations/` calls
   `reset_launch_demo()`"; putting the dev-only demo seed in a subdirectory of
   `platform-migrations/` would make that claim ambiguous. The sibling directory
   makes it literally true and mechanically checkable (dry-run step 9).

8. **Seed 001 guards per-row on `center_name`, not table-wide.** The source
   migration used `where not exists (select 1 from launch_locations)` —
   all-or-nothing, so a partially-populated table stays partially populated. The
   per-row guard converges instead. No unique constraint was added to
   `center_name` to support this (that would be a schema change beyond the
   ticket); the guard is a correlated `NOT EXISTS`, and the backfill's pre-check
   independently asserts each mapped `center_name` matches exactly one row.

9. **Ticket miscount: "13 stay null" should be 14.** 25 − 11 = 14, and the spec's
   own enumeration lists 14 (2 ambiguous + 3 in development + 4 archived + 5
   unmatched). The 14 rows are the authoritative set; no mapping is missing.
   Noted in `MAPPING-REPORT.md`.

10. **The five Active-but-unmatched stores are worth your attention** (Elite,
    Factory 52, Newport, Oakley, St. Elizabeth). They are Active in the Launch
    directory, so a `public.locations` row would be expected, but none with a
    plausible name exists. That is a data question — either the spine's location
    list is incomplete or those Launch rows are stale — not a matching question,
    so the backfill leaves them null rather than inventing links.

11. **The local Supabase stack for `apps/launch` was stopped and restarted.** Its
    containers had exited 8 days ago (SIGKILL, stale), so `supabase start`
    reported "already running" and failed. `supabase stop` then `supabase start`
    fixed it. Local only; the data volume was preserved and the project's own
    `postgres` database was never modified — the dry-run works in a separate
    scratch database.

---

## Explicitly not done (out of scope, by design)

- **No app repointing.** No env vars, no `.schema('launch')`, no role-gating in
  app code. Spec assumption 6 — a separate follow-on so the cutover is its own
  revertable event. `apps/launch` still points at `betterblend-launch`.
- **No exposed-schemas change.** Adding `launch` to the platform's PostgREST
  exposed schemas is a project config flag applied at the orchestrator
  checkpoint, kept out of `.sql` per the spec. Documented in `APPLY-ORDER.md`.
- **No changes to `apps/launch/supabase/migrations/` or `seeds/`.** They still
  serve local dev and the standalone project.
- **No test runner added.**
- **No dependencies added.**

## Handoff notes for the checkpoint

1. Apply files 001 → 002 → seed 001 → seed 002 → file 003, in that order.
   **Do not run `platform-seeds/003_dev_only_demo_data.sql` on the platform
   project.**
2. Flip Exposed schemas to include `launch`.
3. Verify: `select count(*) from launch.launch_locations where location_id is not
   null;` → 11.
4. Review `MAPPING-REPORT.md` — specifically the 2 ambiguous rows and the 5
   Active-but-unmatched rows.
5. The repointing unit must also remove the "Reset demo data" control and must
   **not** use supabase-js cross-schema resource embeds for the operating-location
   name — use the batched `fetchSpineByIds` pattern from
   `apps/hub/src/lib/spine.ts`. This is what broke the Library read layer in
   LYS-429.
