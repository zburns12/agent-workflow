# Dispatch Spec — LYS-411: Author outreach schema

**Issue:** LYS-411 · **Branch:** `agent/betterblend-outreach-schema` · **Base:** `origin/main` @ `a5d4fe9`
**Worktree:** `~/code/.worktrees/betterblend/outreach-schema` (repo root — run from here, not from `apps/outreach`)
**Module:** `apps/outreach` (`@betterblend/outreach`) in the BB platform monorepo · **Tier:** A · **Model:** Opus (T3)
**Status of blockers:** LYS-416 (fork) Done. LYS-421 (consolidation) Done. Unblocked.

## Mission

Author the complete outreach target schema in the `apps/outreach` Prisma setup, targeting a dedicated `outreach` Postgres schema in the `betterblend-platform` Supabase project. Greenfield: no legacy data migrates (all prior outreach data was demo-only and is discarded). This ticket is schema, migrations, state-machine helper, and seed script only. No auth work (LYS-412), no feature code.

## Hard boundaries

- Prisma owns and migrates ONLY the `outreach` schema. Never touch `public`, `library`, or `launch`. `public` is migrated exclusively by platform migrations.
- Do NOT create Prisma models for spine tables (`public.organizations`, `public.locations`, `public.profiles`, `public.user_roles`). Join via raw SQL where needed.
- One canonical schema owner: `apps/outreach/prisma/schema.prisma`. The standalone `~/code/outreach-saas` repo is a history archive only and is not part of this monorepo — do not read from or write to it.
- lysten-agent-guardrails apply in full. No destructive DB ops, no `.env` reads, no pushes to main.
- **Never run migrations against the real database.** `DATABASE_URL` in this repo points at the live `betterblend-platform` Supabase project (ref `herahfrfgdstijhduaqf`) which serves Hub, Library and Launch users right now. `prisma migrate deploy`, `prisma db push` and `prisma db execute` are denied at the permission layer. Create your own local shadow/dev Postgres and point a shell-local `DATABASE_URL`/`SHADOW_DATABASE_URL` at it.

## Database setup

- `DATABASE_URL` → `betterblend-platform` (ref `herahfrfgdstijhduaqf`), scoped to the `outreach` schema (connection-string `?schema=outreach` or Prisma `schemas` config — pick one, document the choice in the PR).
- Outreach tables carry `organizationId` / `locationId` UUID columns. FK constraints to `public.organizations(id)` / `public.locations(id)` are added via a hand-written SQL migration file (Prisma cannot express cross-schema FKs to unmanaged tables — write the `ALTER TABLE ... ADD CONSTRAINT` yourself inside a normal migration).
- Shadow/test DBs will not have the spine. Create `prisma/spine-fixture.sql` containing minimal DDL for the four spine tables (columns needed for FKs and the seed script only) and apply it to shadow/test databases before outreach migrations. Never apply the fixture to a real environment.

## Models to author

**Entity layer**
- `Business` — slimmed to Google Places facts only. No pursuit state, no contact columns. Carry dedup normalization fields + indexes: `normalizedName`, `city`, `state`, `zip`, `domain`. Composite unique `@@unique([organizationId, placeId])`.
- `Event` — per target-architecture doc §2: `eventType`, start/end dates, venue, lat/lng, `source`, `sourceUrl`, `externalId`, `estimatedAttendance`. Unique on `[organizationId, source, externalId]` where externalId present; fuzzy dedup is engine-side (LYS-391), not schema-side.
- `Contact` — org-scoped ledger. Multi-contact with fallback chain (ordinal/priority), dedup normalization fields.

**Pursuit layer**
- `Opportunity` — polymorphic target (Event | Business), owned by a location via `locationId`. Status enum: `identified → enriched → queued → contacted → responded → booked → handed_off`, plus `dead` and `snoozed`. Transitions enforced in code (see helper below), never by ad-hoc string writes.
- `Thread` / `Message` — append-only send/reply trail. No updates to sent messages; corrections are new rows.
- `Booking` — `format` (truck | catering), headcount, terms, address, contact ref, notes.

**Config layer**
- `Template` — org-scoped: `audienceCategory`, `channel`, subject/body token fields, `offerRules` JSON (encodes the dual-offer logic: truck on-site vs drop-off catering at 15% off — schema stores it, drafting interprets it).
- `SourceConfig` — per-org adapter enablement + budget caps; per-location territory center + per-category radius. Leave room for the CalendarSource registry (LYS-480) as a sibling model or JSON block — do not build it here, just don't paint it into a corner.

**Ops layer (carry shapes from audit §1)**
- `EmailSuppression` — model as-is from the old repo, re-scoped to org. Starts empty.
- `ApiUsageLog`, `PipelineJob`, `EnrichmentAttempt` — carry shapes for observability. `PipelineJob` will back the Railway worker (decided 2026-08-05: reuse the ABS Railway background-worker pattern), so include status, attempts, idempotency key, and payload columns.

## State-machine helper

`lib/opportunity-state.ts` (or equivalent): an explicit allowed-transitions map and a `transition(opportunity, next)` helper that throws on illegal moves. `dead` and `snoozed` reachable from any active state; `snoozed` resumes to its prior state. All status writes in future code go through this helper — export it as the only public API for status changes. Unit tests must reject out-of-order transitions (this exists because of the old repo's `sendStatus` casing bug — silent skips are the failure mode being designed out).

## Seed script

- Resolve the real BB org and its 14 locations at runtime by querying the spine (lookup by org slug/name) — never hardcode UUIDs.
- Create synthetic sample rows for every model: a few Businesses, Events (one per source type), Contacts with a fallback chain, Opportunities spread across states (created via the transition helper, proving it), a Thread/Message pair, a Booking, two Templates (truck + catering with offerRules), SourceConfig per location.
- Idempotent: re-running does not duplicate.
- Seed runs against your LOCAL dev DB (spine supplied by `spine-fixture.sql` with rows matching the real BB org slug / 14 location names). Do not run it against the live project.

---

# Orchestrator pre-dispatch notes — READ BEFORE THE GREEN BAR

Everything below was verified against `origin/main @ a5d4fe9` on 2026-08-06 and resolves ambiguities in the original ticket. Where this section and the sections above disagree, **this section wins**.

## 1. What is actually in the repo right now

`apps/outreach/prisma/schema.prisma` is the **live legacy schema** — 625 lines carried in wholesale by the LYS-416 subtree. It contains:

- NextAuth models: `User`, `Account`, `Session`, `VerificationToken`, `Profile`, enum `ProfileRole`
- Legacy domain: `Campaign`, `Business` (fat), `CampaignBusiness`, `Email`, `Tenant`, `Territory`, `SourceRecord`, `QueueWeek`, `QueueItem`, `Blast`, `BlastDraft`, enums `QueueItemStatus`/`BlastStatus`/`BlastDraftStatus`
- Ops: `EmailSuppression`, `PipelineJob`, `EnrichmentAttempt`, `ApiUsageLog`

There is exactly one migration: `prisma/migrations/20260721115342_initial_baseline` (the clean LYS-215 baseline).

**61 files** under `app/ lib/ components/ hooks/ scripts/ tests/` call `prisma.*` against these models — `tenant` in 19 files, `business` in 19, `blast` in 16, `email` in 12, `territory` in 10, `queueItem` in 6, `campaign` in 4, `queueWeek` in 4, `sourceRecord` in 2.

## 2. The decision Zach made (2026-08-06) — greenfield now, gate narrowly

Replace `schema.prisma` with the target model set. **Do not preserve the legacy domain models** (`Campaign`, `CampaignBusiness`, `Email`, `Tenant`, `Territory`, `SourceRecord`, `QueueWeek`, `QueueItem`, `Blast`, `BlastDraft` and their enums) — they are deliberately deleted here.

Consequences you are expected to accept, not fix:

- **Those 61 files will stop compiling.** That is expected and in-scope-as-breakage. Repairing them is LYS-413 / LYS-414 / LYS-415 ("port battle-tested craft behind new interfaces"). **Do not port app code in this ticket.**
- Ignore the original ticket's "additive migrations only" phrasing — it contradicts "Business slimmed / models removed" and Zach resolved it in favour of the greenfield rewrite. Your migration may drop legacy tables.

**Keep the NextAuth models** (`User`, `Account`, `Session`, `VerificationToken`, `Profile`, `ProfileRole`) exactly as they are. Auth is LYS-412's ticket and is explicitly out of scope; deleting them breaks `middleware.ts` and `api/auth` for no benefit. Note in SUMMARY.md that they are knowingly parked in the `outreach` schema pending LYS-412.

## 3. Green bar — this list replaces the ticket's

Must be GREEN:

1. `./gates.sh` from the **worktree root** (= `pnpm lint` + `pnpm typecheck`; root `TEST_CMD` is empty).
   Verified: turbo resolves `@betterblend/outreach#typecheck -> <NONEXISTENT>` because `apps/outreach/package.json` has no `typecheck` script, so root typecheck does not cover outreach. Outreach only receives `next lint`, which does not type-check. **Do not add a `typecheck` script to `apps/outreach/package.json`** — that would drag the known-broken app code into the root gate. Leave that to LYS-413.
2. `npx prisma validate --schema apps/outreach/prisma/schema.prisma`.
3. Migrations apply cleanly, from scratch, against a **local** shadow DB pre-seeded with `prisma/spine-fixture.sql`.
4. FK constraints to the spine verified — an insert with a bogus `organizationId` must fail. Show the psql transcript in SUMMARY.md.
5. `npx prisma generate` succeeds and the generated client typechecks against a **new** smoke-test consumer file that touches every new model. This is your substitute for full-app typecheck — it must be real, not a stub.
6. State-machine tests pass, including rejection of every illegal transition, `dead`/`snoozed` from each active state, and `snoozed` resuming to its prior state.
7. Seed script runs idempotently against the local dev DB (run it twice; row counts identical).
8. Audit §1 do-not-lose checklist verified present: dedup fields + indexes, `EmailSuppression`, composite uniques, `ApiUsageLog` / `PipelineJob` / `EnrichmentAttempt` shapes.

Knowingly RED — do not chase:

- `apps/outreach/gates.sh` (`npx tsc --noEmit`, `npm run test`) will fail on the ~61 legacy call sites. **Run it once anyway, capture the output, and put the full list of broken files in SUMMARY.md** as the handoff inventory for LYS-413/414/415. That inventory is a deliverable of this ticket.
- Any pre-existing vitest test that exercises legacy models. Run only your new tests (`npx vitest run --root apps/outreach <your test paths>`) for green bar #6.

## 4. Review gate

Run `apps/outreach/review.sh` over your commits. Target 0 Critical, 0 Major. One fix cycle max, then report what remains. If `review.sh` fails for reasons rooted in the known-broken legacy call sites rather than your diff, say so explicitly rather than suppressing it.

## 5. Reference docs (both tracked at the worktree root)

- `outreach-greenfield-target-architecture.md` — §2 is the authoritative domain model
- `AUDIT.md` — §1 is the do-not-lose checklist

## 6. Ambiguity rule

If anything still conflicts between this spec, the target-architecture doc, `AUDIT.md`, or the repo's actual state: **STOP and report in SUMMARY.md.** Do not guess. Section 2 above already resolves the greenfield-vs-additive and app-code-breakage questions — you do not need to re-litigate those.

## 7. Hard stop

You are push-denied and merge-denied by design. Commit on `agent/betterblend-outreach-schema` and stop. The orchestrator pushes and opens the PR. Do not deploy, do not touch the live database, do not run `vercel`.

## 8. Deliverables

- Commits styled `feat(LYS-411): ...`
- `.agent/SUMMARY.md` at the worktree root containing: files changed; green-bar results item by item (with the psql FK transcript and the twice-run seed counts); the broken-call-site inventory from §3; assumptions you had to make beyond this spec; anything you flagged under §6.
- Final step: `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/outreach-schema finished` (or `gates-failed` if the green bar in §3 is red after your one retry).
