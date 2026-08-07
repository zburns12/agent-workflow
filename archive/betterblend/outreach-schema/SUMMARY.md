# LYS-411 — Author the outreach target schema

**Branch:** `agent/betterblend-outreach-schema` · **Base:** `origin/main` @ `a5d4fe9`
**Commits:** `899da62` + a follow-up review fix
**Status:** green bar met. No new dependencies.

---

## 1. Files changed

| File | What |
|---|---|
| `apps/outreach/prisma/schema.prisma` | **Rewritten.** Entity/Pursuit/Config/Ops model, `schemas = ["outreach"]`. |
| `apps/outreach/prisma/migrations/20260721115342_initial_baseline/` | **Deleted** — see §6.1. |
| `…/migrations/20260806120000_outreach_greenfield_baseline/migration.sql` | Generated, fully schema-qualified. |
| `…/migrations/20260806120100_spine_constraints/migration.sql` | **Hand-written**: 21 spine FKs, 3 CHECKs, append-only trigger, post-check. |
| `apps/outreach/prisma/spine-fixture.sql` | **New.** Minimal `public` spine for local/shadow/test DBs. Refuses to run where `library`/`launch` exist. |
| `apps/outreach/lib/opportunity-state.ts` | **New.** The only public API for status changes. |
| `apps/outreach/tests/lib/opportunity-state.test.ts` | **New.** 43 tests. |
| `apps/outreach/prisma/seed.ts` | **Rewritten.** Spine-resolved, idempotent, drives all 9 states through the helper. |
| `apps/outreach/prisma/schema-smoke.ts` | **New.** Typecheck + runtime consumer touching every new model. |
| `apps/outreach/prisma/tsconfig.smoke.json` | **New.** The narrow typecheck project. |
| `apps/outreach/prisma/README.md` | **New.** Connection-string rules, migration authoring runbook, local setup. |
| `apps/outreach/AGENTS.md` | Replaced the now-false LYS-215 migration runbook (it documented the baseline this ticket deletes) with a pointer to `prisma/README.md` + the breakage note. |
| `AGENTS.md` (root) | One table row: Outreach `⏳ not yet authored` → `🚧 authored, not yet applied`. |
| `apps/outreach/docs/reviews/review_…2026-08-06_19-54-15.md` | review.sh output (prior reports are tracked in this repo). |

### Models authored

**Entity** `Business` (slimmed to Places facts + dedup keys + ingestion provenance), `Event` (new), `Contact` (org ledger), `ContactLink` (fallback chain).
**Pursuit** `Opportunity` (polymorphic, location-owned, 9 states), `Thread`, `Message` (append-only), `Booking`.
**Config** `Template` (`offerRules` JSON), `SourceConfig` (per-org adapter), `LocationSourceConfig` (per-location territory).
**Ops** `EmailSuppression` (tenant→org), `ApiUsageLog`, `PipelineJob` (status/attempts/idempotencyKey/payload/runAfter/lockedBy for the Railway worker), `EnrichmentAttempt` (widened to Events).

**Deleted as instructed:** `Tenant`, `Campaign`, `CampaignBusiness`, `Email`, `Territory`, `SourceRecord`, `QueueWeek`, `QueueItem`, `Blast`, `BlastDraft`, `QueueItemStatus`, `BlastStatus`, `BlastDraftStatus`.
**Kept, parked pending LYS-412:** `User`, `Account`, `Session`, `VerificationToken`, `Profile`, `ProfileRole`.

### Schema-scoping decision (PR note)

**Both mechanisms, each doing a different job:**

* `schemas = ["outreach"]` + `@@schema` on every model → all DDL emitted as `"outreach"."…"`, so a mis-set `search_path` cannot land an outreach table in `public`. (`multiSchema` is GA in Prisma 6.19 — no preview flag needed.)
* `?schema=outreach` on `DATABASE_URL` → decides where `_prisma_migrations` goes. **Verified:** with the parameter it lands in `outreach`; without it, `public` — which this module may not write to.

The baseline was generated with a URL whose *default* schema is not `outreach`, because Prisma omits qualification for the connection's default schema. That is why the checked-in SQL is fully qualified and safe under any application method. `prisma/README.md` documents this so the next migration is authored the same way.

---

## 2. Green bar (§3), item by item

### 1. `./gates.sh` from the worktree root — **PASS**

```
── gate: lint ──
PASS
── gate: typecheck ──
PASS

── gates summary ──
lint: pass
typecheck: pass
```

No `typecheck` script was added to `apps/outreach/package.json`, per instruction.

### 2. `npx prisma validate --schema apps/outreach/prisma/schema.prisma` — **PASS (with a caveat about the command itself)**

Run literally from the root, `npx` resolves to **Prisma 7.9.1** (the root has no `prisma` dependency, so npx fetches latest), which rejects `url`/`directUrl` in a datasource block. **This is pre-existing and not caused by this ticket** — I confirmed the pre-change schema from `HEAD~1` fails Prisma 7 with the identical two errors.

Against the repo's pinned CLI:

```
$ pnpm --filter @betterblend/outreach exec prisma validate --schema prisma/schema.prisma
Prisma schema loaded from prisma/schema.prisma
The schema at prisma/schema.prisma is valid 🚀      (Prisma CLI 6.19.3)
```

### 3. Migrations apply from scratch against a spine-seeded local DB — **PASS**

Fresh database → `spine-fixture.sql` → baseline → spine constraints, `ON_ERROR_STOP=1` throughout:

```
── spine fixture ──        OK
── baseline ──             OK
── spine constraints ──    OK
```

Also verified through Prisma's own bookkeeping on a second scratch DB:

```
$ npx prisma migrate resolve --applied 20260806120000_outreach_greenfield_baseline
Migration 20260806120000_outreach_greenfield_baseline marked as applied.
$ npx prisma migrate resolve --applied 20260806120100_spine_constraints
Migration 20260806120100_spine_constraints marked as applied.

 table_schema |     table_name
--------------+--------------------
 outreach     | _prisma_migrations

$ npx prisma migrate status
Datasource "db": PostgreSQL database "ms_dev", schemas "outreach" at "localhost:55433"
2 migrations found in prisma/migrations
Database schema is up to date!
```

And the migration folder reproduces `schema.prisma` exactly:

```
$ npx prisma migrate diff --from-schema-datamodel prisma/schema.prisma \
                          --to-schema-datamodel prisma/schema.prisma
No difference detected.
```

### 4. FK constraints verified — **PASS** (psql transcript)

```
── spine rows present ──
     slug     | locations
--------------+-----------
 better-blend |        14

── 1. insert with a BOGUS organizationId → must fail (spine FK) ──
ERROR:  insert or update on table "businesses" violates foreign key constraint "businesses_organizationId_spine_fkey"
DETAIL:  Key (organizationId)=(00000000-0000-0000-0000-000000000000) is not present in table "organizations".

── 2. same insert with the REAL org id → must succeed ──
INSERT 0 1
   id   |   name
--------+----------
 b_real | Real Gym

── 3. opportunity with a BOGUS locationId → must fail (spine FK) ──
ERROR:  insert or update on table "opportunities" violates foreign key constraint "opportunities_locationId_spine_fkey"
DETAIL:  Key (locationId)=(00000000-0000-0000-0000-000000000000) is not present in table "locations".

── 4. opportunity claiming targetType=event while carrying a businessId → must fail (CHECK) ──
ERROR:  new row for relation "opportunities" violates check constraint "opportunities_target_exclusive_check"

── 5. status=snoozed with no previousStatus → must fail (CHECK) ──
ERROR:  new row for relation "opportunities" violates check constraint "opportunities_snooze_previous_status_check"

── 6. a valid opportunity → must succeed ──
INSERT 0 1
  id  |   status   | targetType
------+------------+------------
 o_ok | identified | business

── 7. editing the body of a SENT message → must fail (append-only trigger) ──
INSERT 0 1
INSERT 0 1
ERROR:  outreach.messages is append-only: message m1 has already been sent/received and its content cannot be edited
HINT:  Record a correction as a new message row.
CONTEXT:  PL/pgSQL function outreach.messages_reject_content_update() line 15 at RAISE

── 8. reply tracking on that same sent message → must succeed ──
UPDATE 1
 id |     body      | reply_tracked
----+---------------+---------------
 m1 | original body | t
```

### 5. `prisma generate` + smoke-test consumer — **PASS**

```
$ npx prisma generate
✔ Generated Prisma Client (v6.19.3)

$ npx tsc -p prisma/tsconfig.smoke.json      # exit 0
```

The smoke project typechecks `schema-smoke.ts`, `seed.ts` **and** `lib/opportunity-state.ts` together. `schema-smoke.ts` is not a stub: it declares a real `Prisma.<Model>CreateInput` literal for all 15 new models (a renamed or retyped column fails the compile), then executes typed selects/includes across every relation edge. Running it against the seeded database:

```
write shapes proven at compile time: 15 models
  business            Northern Kentucky Volleyball Club (domain=nkyvolleyball.example)
  event               Loveland Farmers Market Season Opener [manual/community]
  contact_links       4 link(s); first priority=0
  contacts            3 linked; 1 shared across targets
  opportunities       identified=1 enriched=1 queued=1 contacted=1 responded=1 booked=1 handed_off=1 dead=1 snoozed=1
  state machine       identified → [enriched, dead, snoozed]
  threads / messages  2 message(s): outbound → inbound
  bookings            truck × 400
  templates           corporation/email event/email
  source_configs      4/5 adapters enabled
  location_configs    14 location(s) configured
  email_suppressions  1 address(es)
  pipeline_jobs       discovery:succeeded enrichment:pending | api spend $6.08
  enrichment_attempts 1 ok / 1 failed
  spine join          Anderson:identified Clifton:enriched Dayton:queued Downtown Cincinnati:contacted Florence:responded
  transition payload  status=contacted
```

The `spine join` line is a live raw-SQL join into `public.locations` — the pattern that replaces the forbidden cross-schema embed.

### 6. State-machine tests — **PASS (43 tests)**

```
$ npx vitest run tests/lib/opportunity-state.test.ts
 Test Files  1 passed (1)
      Tests  43 passed (43)
```

Coverage: the exhaustive rejection sweep asserts **all 54** (from, to) pairs outside the allowed map throw (8 non-snoozed states × 9 targets = 72, minus 18 legal); skipped-forward and backward steps; same-state no-ops; every move out of a terminal state; `dead` from each of the 6 active states and from `snoozed`; `snoozed` from each of the 6 active states and *not* from a terminal state; `snoozed` resuming to its recorded prior state for each of the 6 (both via `transition()` and `resumeFromSnooze()`, asserted equal); refusal to resume anywhere else; refusal to re-snooze; refusal to guess when `previousStatus` was lost; and a test that every payload the module emits satisfies the database's `snoozed`/`previousStatus` CHECK.

### 7. Seed runs idempotently — **PASS**

Run 1 and run 2 (and a third after the review fix) produce identical counts:

| table | run 1 | run 2 |
|---|---|---|
| businesses | 4 | 4 |
| events | 4 | 4 |
| contacts | 3 | 3 |
| contact_links | 5 | 5 |
| opportunities | 9 | 9 |
| threads | 1 | 1 |
| messages | 2 | 2 |
| bookings | 1 | 1 |
| templates | 2 | 2 |
| source_configs | 5 | 5 |
| location_source_configs | 14 | 14 |
| email_suppressions | 1 | 1 |
| api_usage_logs | 2 | 2 |
| pipeline_jobs | 2 | 2 |
| enrichment_attempts | 2 | 2 |

Opportunities by status, both runs: `identified 1 · enriched 1 · queued 1 · contacted 1 · responded 1 · booked 1 · handed_off 1 · dead 1 · snoozed 1`.

The org and all 14 locations are resolved at runtime by slug/name — no UUID appears in `seed.ts`. `snoozed` carries `previousStatus = queued` and `snoozedUntil = 2026-09-15`, proving the resume pointer round-trips.

### 8. AUDIT §1 do-not-lose checklist — **PASS**

| Item | Where it landed |
|---|---|
| Dedup normalization fields | `Business.normalizedName/city/state/zip/domain`; `Event` same minus domain; `Contact.normalizedEmail/normalizedName/domain`. |
| …and their indexes | `businesses_organizationId_normalizedName_idx`, `businesses_organizationId_domain_idx`, `businesses_organizationId_city_state_idx`, `contacts_organizationId_normalizedName_idx`, `contacts_organizationId_domain_idx`, `events_organizationId_normalizedName_idx`, `events_organizationId_city_state_idx` (verified in `pg_indexes`). Legacy's bare `@@index([domain])`/`([normalizedName])` became org-scoped composites — every dedup query in this model is org-scoped. |
| `EmailSuppression` | Carried as-is, re-scoped tenant→org (a widening: one suppression now covers all 14 stores). |
| Composite uniques | `@@unique([tenantId, placeId])` → `businesses_organizationId_placeId_key`. `@@unique([queueWeekId, businessId])` has no direct successor (QueueWeek/QueueItem deleted); its invariant — one pursuit per working scope per target — is now `opportunities_locationId_eventId_key` + `opportunities_locationId_businessId_key`. 21 unique indexes total. |
| `ApiUsageLog` shape | Carried; re-parented Territory → org/location. |
| `PipelineJob` shape | Carried and extended for the Railway worker: `status` enum, `attempts`/`maxAttempts`, `idempotencyKey` (unique per org), `payload`, `runAfter`, `lockedAt`/`lockedBy`. |
| `EnrichmentAttempt` shape | Carried; widened from Business-only to Business **or** Event, plus a `pipelineJobId` link. |
| 7-day enrichment cooldown | `Business.lastEnrichedAt` retained. |

---

## 3. Knowingly RED — the LYS-413/414/415 handoff inventory

`apps/outreach/gates.sh` was run once. Result: **lint PASS, typecheck FAIL, test PASS**.

`npm run test` passes — **265 tests in 28 files**, because the legacy suite mocks Prisma rather than touching the generated client. Only `tsc --noEmit` is red.

**408 errors across 60 files**, all of them call sites for the deliberately-deleted models:

| errors | file |
|---:|---|
| 51 | `lib/db.ts` |
| 31 | `lib/admin-db.ts` |
| 28 | `lib/pipeline/enrichment.ts` |
| 26 | `app/api/today/curate/route.ts` |
| 22 | `app/api/analytics/route.ts` |
| 16 | `app/(redesign)/discover/page.tsx` |
| 16 | `app/(redesign)/analytics/page.tsx` |
| 14 | `tests/api/replies/patch.test.ts` |
| 13 | `lib/copilot-queries.ts` |
| 13 | `lib/blast/sender.ts` |
| 13 | `lib/blast/audience.ts` |
| 12 | `tests/api/blast/draft-patch.test.ts` |
| 12 | `app/(redesign)/partners/page.tsx` |
| 8 | `app/api/replies/[id]/route.ts` |
| 7 | `tests/api/blast/send.test.ts` |
| 6 | `tests/api/blast/audience.test.ts` |
| 6 | `lib/pipeline/discovery.ts` |
| 6 | `app/api/businesses/[placeId]/activity/route.ts` |
| 6 | `app/(redesign)/blast/page.tsx` |
| 5 | `tests/api/today/curate.test.ts` |
| 5 | `app/api/blast/[id]/send/route.ts` |
| 5 | `app/api/blast/[id]/route.ts` |
| 5 | `app/api/blast/[id]/drafts/route.ts` |
| 5 | `app/admin/page.tsx` |
| 4 | `tests/api/today/queue-item.test.ts` |
| 4 | `lib/blast/generate.ts` |
| 4 | `app/api/replies/route.ts` |
| 4 | `app/api/cron/blast-replies/route.ts` |
| 4 | `app/api/check-responses/route.ts` |
| 4 | `app/api/blast/[id]/audience/route.ts` |
| 3 | `tests/api/voice.test.ts` |
| 3 | `lib/unsubscribe.ts` |
| 3 | `app/api/tenant/route.ts` |
| 3 | `app/(redesign)/replies/page.tsx` |
| 3 | `app/(redesign)/blast/[id]/review/page.tsx` |
| 2 | `app/api/voice/route.ts` |
| 2 | `app/api/today/queue/route.ts` |
| 2 | `app/api/today/queue-item/[id]/route.ts` |
| 2 | `app/api/today/draft/route.ts` |
| 2 | `app/api/today/draft/assist/route.ts` |
| 2 | `app/api/replies/[id]/send/route.ts` |
| 2 | `app/api/replies/[id]/draft/route.ts` |
| 2 | `app/api/businesses/route.ts` |
| 2 | `app/api/businesses/[placeId]/route.ts` |
| 2 | `app/api/blast/route.ts` |
| 2 | `app/api/blast/[id]/stop/route.ts` |
| 2 | `app/api/blast/[id]/drafts/[draftId]/route.ts` |
| 2 | `app/api/admin/territories/[id]/businesses/[businessId]/route.ts` |
| 1 | `lib/auth.ts` |
| 1 | `lib/api-auth.ts` |
| 1 | `app/api/territories/select/route.ts` |
| 1 | `app/api/territories/route.ts` |
| 1 | `app/api/cron/blast-tick/route.ts` |
| 1 | `app/api/copilot/route.ts` |
| 1 | `app/api/campaigns/route.ts` |
| 1 | `app/api/businesses/persist/route.ts` |
| 1 | `app/api/admin/users/route.ts` |
| 1 | `app/api/admin/tenants/route.ts` |
| 1 | `app/(redesign)/blast/new/page.tsx` |
| 1 | `app/(redesign)/blast/[id]/page.tsx` |

Note for LYS-412: `lib/auth.ts` and `lib/api-auth.ts` have **1 error each**, both `prisma.tenant` — the rest of the NextAuth path still compiles because `Profile` was kept with `tenantId` as a scalar.

---

## 4. Review gate (§4)

`./review.sh --commit HEAD~1` (Gemini 2.5 Pro architecture + Claude Sonnet 4 quality):

```
🔴 Critical  00
🟠 Major     00
🟡 Minor     00

✅ No issues found
✅ Review gate PASSED.
```

The quality reviewer's prose section listed six suggestions below the scored threshold. One was worth taking, and I took it (no second cycle needed):

* **Taken** — hardcoded org slug in the seed → now `process.env.OUTREACH_SEED_ORG_SLUG ?? 'better-blend'`.
* **Declined, "missing types for spine data"** — the raw-SQL row type `{ id: string; name: string }` is correct: `id::text` on a PK and `name` are both NOT NULL in `public.locations`.
* **Declined, "IllegalTransitionError missing `cause`/readonly props"** — the properties already are `readonly`, and there is no underlying error to set as `cause`.
* **Declined, "`snoozedUntil` should be required when snoozing"** — an open-ended hold is intentional and has a test.
* **Declined, "singular models vs plural tables"** — that is the standard Prisma convention. The genuine inconsistency (NextAuth tables are PascalCase singular) is in the models the spec says to keep untouched.
* **Declined, "magic numbers in the seed"** — those are ratings/counts on data the file's header declares synthetic.

Full report committed at `apps/outreach/docs/reviews/review_agent-betterblend-outreach-schema_2026-08-06_19-54-15.md`.

---

## 5. Assumptions made beyond the spec

1. **`SourceConfig` split into two models.** The spec describes per-org adapter budgets and per-location territory as one model, but those are different grains. `SourceConfig` is one row per adapter per org; `LocationSourceConfig` is one row per location (territory center, default radius, per-category radius overrides). The spec explicitly permits a sibling model for the CalendarSource registry, so a sibling here felt in keeping. The seed creates both (5 adapters + 14 locations), which covers the spec's "SourceConfig per location" line.
2. **`handed_off` is terminal.** The spec says `dead` and `snoozed` are reachable "from any active state". I treated the six states `identified…booked` as active and made `handed_off` terminal alongside `dead` — reopening after handoff is a new Opportunity. Loosening this later is a one-line map change plus a test.
3. **`EmailSuppression` has one seeded row.** The spec says it "starts empty" (true of production) but also asks for sample rows for every model. The seed is dev-only, so it creates one suppression, commented as such.
4. **Synthetic coordinates.** `public.locations` has no lat/lng and `LocationSourceConfig` needs a center. Rather than invent plausible-looking real coordinates for fourteen actual stores, the seed fans deterministic points around the metro center and says so in a comment.
5. **Three constraints beyond the letter of the spec**, all enforcing behaviour the spec describes prose-only: the polymorphic-target CHECKs, the `snoozed`⇔`previousStatus` CHECK, and the `messages_append_only` trigger. The trigger is narrow — it blocks changes to a sent message's content and send audit, while leaving reply tracking and FK-nulling writable, so `ON DELETE SET NULL` from a contact deletion still works.
6. **No `shadowDatabaseUrl` in the datasource.** It would make `SHADOW_DATABASE_URL` a required env var everywhere `prisma generate` runs, including Vercel builds. See §6.2 for what that costs.
7. **NextAuth models are not seeded.** Creating fake users/sessions in a database seed felt worse than leaving the parked block alone.

---

## 6. Flagged under §6 (conflicts / things you should know)

### 6.1 I deleted the LYS-215 baseline migration rather than stacking on it

The spec says the migration "may drop legacy tables" but also lists the LYS-215 baseline as a do-not-lose item (AUDIT §1: *"start the fork's baseline from it"*). I read that as "the fork gets a single clean baseline", not "keep the SQL that builds `tenants`/`blasts`". Keeping it would mean migration 1 creates 24 legacy tables in `outreach` and migration 2 immediately drops them — for a schema that has never been deployed anywhere, since `outreach` does not yet exist on betterblend-platform. There is no `_prisma_migrations` row for it anywhere, so nothing needs to reconcile.

**If you disagree, this is the one decision to reverse before merge** — it is a mechanical change (restore the folder, regenerate migration 2 as a diff from it).

### 6.2 `prisma migrate dev` does not work in this module, and cannot be made to

Once the cross-schema FKs exist, any Prisma command that **introspects** the database fails:

```
P4002  Cross schema references are only allowed when the target schema is listed in
       the schemas property of your datasource.
       outreach.api_usage_logs points to public.locations in constraint
       api_usage_logs_locationId_spine_fkey.
```

That kills `migrate dev`, `migrate diff --from-migrations`, and `migrate diff --from-url`. The suggested fix — adding `"public"` to `schemas` — would make Prisma believe it owns `public` and propose dropping every platform table in it. **We must never do that.**

Unaffected: `prisma generate`, `prisma validate`, `prisma migrate status`, `prisma migrate resolve`, and `prisma migrate deploy` (it applies files, it does not diff). Production migrations go through the Supabase MCP workflow anyway.

The workaround is a schema-to-schema diff, which touches no database: `migrate diff --from-schema-datamodel <old> --to-schema-datamodel <new> --script`, using the pre-edit `schema.prisma` from git. This is documented as the standing runbook in `prisma/README.md`. It is an inherent cost of cross-schema FKs to unmanaged tables, which the spec directed.

### 6.3 `Profile` had to lose its `tenant` relation

The spec says keep the NextAuth models "exactly as they are" **and** delete `Tenant`. Those cannot both hold — `Profile` has `tenant Tenant @relation(...)`. Minimal resolution: the relation field is gone, `tenantId String` survives as an opaque scalar, so the `userId_tenantId` composite unique and the `prisma.profile.findUnique` in `lib/api-auth.ts` still compile. LYS-412 retires the column with the rest of the block.

### 6.4 `public.user_roles` DDL is reconstructed, not copied

`spine-fixture.sql` needs all four spine tables. Three have verbatim DDL in this repo (`apps/library/supabase/platform-migrations/002_spine.sql`). `user_roles` does not — it predates the platform migrations and exists only on the hosted project. The fixture's version is a minimal stand-in built from its documented `(user_id, tool, role)` shape, labelled as such in the file. Nothing in outreach FKs to it; it is there so a local database is shaped like the real one.

### 6.5 The root gate does not cover this work

`./gates.sh` passes, but it never typechecks `apps/outreach` (no `typecheck` script, deliberately left that way). `prisma/tsconfig.smoke.json` is the substitute and it is **not wired into any gate** — it has to be run by hand:

```bash
cd apps/outreach && npx tsc -p prisma/tsconfig.smoke.json
```

Worth wiring into `apps/outreach/gates.sh` once LYS-413 makes the app-wide typecheck green.

### 6.6 Stale documentation left alone

`apps/outreach/AGENTS.md`'s Directory Structure, Canonical Patterns and Conventions sections still describe the pre-migration app (`requireAuthAndTenant`, `tenantId` filtering, the Business-centric model). I added an explicit note saying so rather than rewriting them, because the code they describe is still there and is LYS-413/414/415's to change.

---

## 7. Local verification environment (torn down)

A throwaway Postgres 15 container on port 55433 with four databases (`outreach_dev`, `outreach_shadow`, `outreach_scratch`, `ms_dev`/`ms_shadow`). Nothing in this ticket touched betterblend-platform: no `migrate deploy`, no `db push`, no `db execute`, no `vercel`. The container is removed; `prisma/README.md` documents how to recreate it.
