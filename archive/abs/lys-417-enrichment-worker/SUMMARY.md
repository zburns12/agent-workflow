# LYS-417 — Enrichment pipeline wired into UI uploads

Branch: `agent/abs-lys-417-enrichment-worker` · Status: **complete, gates green, e2e verified**.
Stopped at the branch — no merge/push/deploy (Tier-A hard stop).

## What this delivers

Nick can upload a CSV/XLSX from the Lists screen and watch it enrich to "ready"
with live per-list progress ("X of Y processed" + a failed count), zero manual
steps. The old path (hard-403 in demo builds, local `intake/` dir a Railway
worker can't see, one bulk write at the end) is replaced with a DB job queue +
Supabase Storage hand-off + an incremental worker.

## Changes

### Database
- **`supabase/migrations/20260722000000_enrichment_jobs.sql`** (new, additive only):
  - `public.enrichment_jobs` table: `id`, `list_id` fk→lists **on delete cascade**,
    `storage_path`, `original_filename`, `status` check(`queued|running|succeeded|failed`)
    default `queued`, `total_contacts`, `processed_contacts`, `failed_contacts`,
    `error_detail`, `started_at`, `finished_at`, `created_at`/`updated_at` +
    `set_updated_at` trigger, index on `status` (and `list_id`).
  - RLS enabled with the same `"authenticated full access"` policy as other tables.
  - Provisions the **private** Storage bucket `list-uploads` via `storage.buckets`
    insert (reproducible on `db reset`).
  - No changes to existing tables; `lists.status` enum **not** expanded.
- **`packages/shared/src/database.types.ts`** — regenerated via `npm run db:types`
  (now includes `enrichment_jobs`).
- **`packages/shared/src/index.ts`** — added `EnrichmentJob` interface +
  `EnrichmentJobStatus` type.

### Enrichment package
- **`src/enrich.ts`** — exported the existing per-record `enrichRecord()` (and
  `RunFlags`); guarded the CLI `main()` behind `require.main === module` so the
  worker can import it without triggering a CLI run. **CLI path unchanged** (still
  writes its `_enriched.csv`).
- **`src/output.ts`** — extracted `recordResultToEnrichedRow()` (+ `ENRICHED_HEADERS`)
  from `writeDetailedCsv`, which now reuses it. Behavior-preserving; lets the worker
  derive a contact from one record with identical field logic (no CSV round-trip).
- **`src/intake.ts`** — rewritten from a filesystem-queue worker into the **DB-queue
  poller**: claims one queued job (→`running`, `started_at`), downloads the file from
  Storage to a temp path, normalizes, sets totals, then **per contact** runs the
  waterfall, inserts one `contacts` row, and bumps `processed_contacts` (+
  `lists.enriched_contacts` when the record yielded email/phone/contact). A thrown
  error on one contact is caught → `failed_contacts++`, job continues. On finish:
  job→`succeeded`, list→`ready`. On fatal error: job→`failed` with `error_detail`.
  Single sequential poll loop; `--once` drains the queue and exits.
  `fillList`/`replaceList` remain for the manual bulk-import path.

### Web app
- **`app/api/lists/upload/route.ts`** — writes the file to
  `list-uploads/<listId>/<safe-name>` (service-role client, bypasses Storage RLS),
  creates the placeholder `lists` row (as before), inserts a `queued`
  `enrichment_jobs` row. Rolls back the list/object if a later step fails. Gate
  flipped from `NEXT_PUBLIC_DEMO_MODE` 403 to a dedicated
  `NEXT_PUBLIC_UPLOAD_ENABLED` flag (default off).
- **`lib/lists.ts`** — `getListsWithStats` now also reads the latest
  `enrichment_jobs` row per list and attaches `job` (`status/total/processed/
  failed/errorDetail`) to each `ListCard`.
- **`app/lists/ListsDirectory.tsx`** — upload re-enabled behind
  `NEXT_PUBLIC_UPLOAD_ENABLED`; cards show the `queued → enriching → ready`
  lifecycle badge, a live "X of Y processed" subline with a progress bar and
  per-list failed count (sourced from the job row), and auto-refresh (3s) while any
  job is queued/running.

### Deploy config
- **`railway.json`** + **`nixpacks.toml`** (repo root) — Railway service running
  `npm run worker` (Nixpacks, Node 22, `npm ci`, no build — ts-node from source).
- **`package.json`** (root + enrichment) — added `worker` script
  (`ts-node src/intake.ts`). `intake` alias kept.
- **`.env.example`** (web + enrichment) — documented `NEXT_PUBLIC_UPLOAD_ENABLED`,
  `WORKER_POLL_MS`, `ENRICH_ECONOMY`, `ENRICH_FAULT_COMPANIES`.

## Gate results

`./gates.sh` → **lint: pass · typecheck: pass** (both `apps/web` and
`packages/enrichment` tsconfigs). No test runner configured in this repo.

## Local end-to-end (verified)

1. `supabase start` + `supabase db reset` + applied the new migration; `npm run db:types`.
2. `npm run web`; uploaded a 3-row CSV via the real `/api/lists/upload` route
   (`{ok:true, listId}` 200). One row (`Zzztest Fault Co`) engineered to fail.
3. Ran the worker `--once` with `ENRICH_FAULT_COMPANIES="zzztest fault co"`
   (+`ENRICH_ECONOMY=true` to hold down provider cost). Live provider calls
   enriched Starbucks + Apple (Google Places + Hunter + Apollo).
4. Observed final DB state:
   - `enrichment_jobs`: `status=succeeded, total=3, processed=2, failed=1,
     started_at/finished_at set`.
   - `lists`: `status=ready, total_contacts=3, enriched_contacts=2`.
   - `contacts`: 2 rows inserted with real emails + phones; the failed row wrote
     no contact (isolated).
   - bucket `list-uploads` present, `public=false`.
5. UI: `/lists` renders the `Ready` badge with "3 companies · 1 failed"; a second
   upload rendered the `Queued for enrichment` lifecycle state before the worker ran.

The failing row was exercised via the `ENRICH_FAULT_COMPANIES` ops/test hook
(inert unless set) — see Assumptions.

## Assumptions / conservative calls (beyond the spec)

1. **Upload gate flag** (spec assumption 2): dedicated `NEXT_PUBLIC_UPLOAD_ENABLED`
   (default off), independent of `NEXT_PUBLIC_DEMO_MODE`, so the test-drive build
   enables uploads without unhiding other demo-suppressed surfaces.
2. **`processed_contacts` = successes, `failed_contacts` = failures** (per the spec's
   two increment bullets). The UI computes "X of Y" as `processed + failed` of
   `total`, so the progress bar reaches 100% even with failures; the failed count is
   shown separately. Chosen so progress always completes honestly.
3. **Fatal-job handling**: on a whole-job failure the job goes `failed` with
   `error_detail` and the list is left `enriching` (spec only specified the job).
   The UI keys "still working" on the **job** status, so a failed job stops the poll
   and surfaces "Enrichment failed — <detail>" rather than spinning forever.
4. **Failure injection for the e2e**: added `ENRICH_FAULT_COMPANIES` (comma-sep
   company names) to the worker only — inert unless set. The waterfall catches all
   provider errors internally and the `contacts` schema has no constraint a normal
   row violates, so there was no deterministic natural failure to engineer; this
   documented, off-by-default ops hook makes the per-contact failure path testable.
5. **Worker cost mode**: `ENRICH_ECONOMY` env (defers Firecrawl to a Hunter-miss
   fallback, ~77% fewer Firecrawl credits, same email coverage) — off by default,
   recommended on for production worker runs. Used during the e2e to limit cost.
6. **Idempotency of counters**: single sequential worker keeps running totals in
   memory and writes absolute values each contact (no DB atomic-increment RPC
   needed — matches the "single worker, no concurrency" scope).
7. **Storage-path layout**: `list-uploads/<listId>/<safe-name>` — listId prefix
   namespaces uploads and makes cleanup-on-list-delete straightforward later.

## Railway deploy runbook (Zach — provisioning/secrets/deploy are yours; NOT done here)

The worker is a long-running Node process that polls `enrichment_jobs`. Deploy it
as a **Railway service** (separate from the Vercel web app; they share one Supabase
project).

1. **New Railway service** from this repo/branch. Root = repo root. Nixpacks
   auto-detects `railway.json` + `nixpacks.toml`; start command is `npm run worker`.
2. **Required env vars** on the service:
   - `SUPABASE_URL` — the project API URL (same project as the web app).
   - `SUPABASE_SERVICE_ROLE_KEY` — service role (bypasses RLS + Storage RLS).
   - Provider keys: `GOOGLE_PLACES_API_KEY`, `FIRECRAWL_API_KEY`, `HUNTER_API_KEY`,
     `APOLLO_API_KEY`, `ANTHROPIC_API_KEY`, `BRAVE_API_KEY` (any missing key = that
     provider is skipped, not an error).
   - Optional: `WORKER_POLL_MS` (default `5000`), `ENRICH_ECONOMY=true`
     (recommended — big Firecrawl cost cut, same coverage).
   - Do **not** set `ENRICH_FAULT_COMPANIES` in production (test hook).
3. **Web (Vercel)**: set `NEXT_PUBLIC_UPLOAD_ENABLED=true` on the test-drive build
   to expose upload. Keep it unset on the public demo build.
4. **DB**: apply the new migration to the shared Supabase project (Zach runs
   `supabase db push` / migration against the remote — NOT done here). The
   `list-uploads` bucket is created by the migration.
5. **Verify**: upload a small CSV from Lists → worker log shows it claimed → list
   flips `queued → enriching (X of Y) → ready`. Scale is one sequential worker
   (correct for the test drive; concurrency/retry are explicitly out of scope).

Cost note: every provider call is real money. The worker runs the full waterfall
per contact unless `ENRICH_ECONOMY=true`. Keep test lists small.

## Drafted share-with-client message (for Zach to send Nick)

> Hi Nick — the upload-to-enrich flow is ready for you to test drive. On the Lists
> screen, hit **Upload new list** and drop in a CSV or Excel file (one company per
> row). It'll show up right away as **Queued**, then flip to **Enriching** with a
> live "X of Y processed" progress bar as it works through each company, and land on
> **Ready** when it's done — no manual steps on your end. If a company can't be
> processed it's counted separately as "failed" so the rest of the list still
> completes. Give it a try with a small list first (20–50 rows) so you can watch it
> run end to end, and let me know how it feels. Real contact data (emails/phones)
> gets pulled in automatically as each company finishes.

## Follow-ups (not in scope here)

- Concurrency/retry/rate-limit tuning (explicitly out of scope — one sequential
  worker is correct for the test drive).
- Cleaning up `list-uploads` objects when a list is deleted (the DB row cascades;
  the Storage object does not).
- `contact_name` came back empty in the economy-mode e2e (Firecrawl, the named-
  contact source, is deferred in economy mode) — expected, existing `toCompany`
  behavior, not introduced here.

---

## Post-audit fixes (orchestrator, at verify — cross-vendor Codex/Forge pass)

A cross-vendor audit found two confirmed in-scope correctness bugs on the worker's
error-handling boundary (both in `intake.ts`), fixed here; gates re-run green.

1. **Terminal finalization could false-mark a succeeded job as failed.** Job→`succeeded`
   and list→`ready` were both inside the outer `try`; a transient error on the final
   list-write would fall into the `catch` and flip the just-succeeded job to `failed`
   (a 100%-enriched list rendering "Enrichment failed — …"). Fix: reorder (list→ready
   first), add a `loopDone` guard so the fatal `catch` only marks `failed` for
   pre-completion errors; a finalize-write blip after full processing is logged, not
   recorded as a failure.
2. **A per-contact progress-counter write could abort the whole job.** The
   `processed/failed` (and `enriched_contacts`) writes sat outside the inner
   per-contact try but inside the outer fatal try — one transient blip on a
   non-critical counter write (50 chances on a 50-row list) aborted an otherwise-fine
   job. Fix: counter writes are now best-effort (own try/catch, log + continue). This
   also closes a minor double-count edge (a throwing `enriched_contacts` write inside
   the inner try previously counted an already-inserted contact as failed).

3. **Stale-`running`-job recovery on worker crash/redeploy** (audit finding 1 /
   verify flag 1) — **now implemented at Zach's request.** `requeueStaleJobs()` runs
   once at worker startup: single-worker scope means any job still `running` at boot
   was orphaned by a crashed/redeployed prior run, so it's reset `running`→`queued`
   for a clean reprocess (commented that concurrency would instead need a `started_at`
   age threshold). `processJob` is now **idempotent** — it clears the list's partial
   contacts + resets counters before the loop (matching the existing `fillList`
   pattern), so a reprocess is a clean slate with no duplicate contacts.

   **Live-verified** against local Supabase: crash-simulated a `succeeded` job back to
   `running`/`enriching` with its contacts left in place → ran `worker --once` → it
   logged `↻ requeued 1 stale running job`, cleared the stale contact, re-enriched,
   and landed `succeeded`/`ready` with contacts count == `processed_contacts` (no
   dupes). Non-target job/list untouched.

**Left for review (minor/cosmetic, NOT changed):** `lib/lists.ts` `companies`
(= `total_contacts`) vs actual inserted-contact count diverges on partial lists;
equal-`created_at` job tiebreak is nondeterministic (one job per list in practice).
