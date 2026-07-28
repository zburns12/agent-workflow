# Spec: ABS / lys-417-enrichment-worker

- Linear issue: https://linear.app/lysten/issue/LYS-417
- Repo: ~/code/abs/enrichmentPipeline · module: repo root · tier: A
- Routing: clarity=med blast=high failure-cost=high → **T3** (Opus worker + Codex review at verify)
- Branch: agent/abs-lys-417-enrichment-worker

## Task

Wire the existing enrichment pipeline into UI-driven uploads so Nick can upload a
CSV/XLSX from the Lists screen and watch it enrich to "ready" with live progress,
zero manual intervention (per LYS-417). Today the upload route (`apps/web/app/api/lists/upload/route.ts`)
is hard-403'd in demo builds and stages files to a local `intake/` dir that a
Railway worker can't see; enrichment writes results only in one bulk step at the
end (`supabaseSync.fillList`), so there's no per-contact progress. Deliver: a DB
**job-queue table**, a **Supabase Storage** file hand-off, a **Railway worker**
that claims queued jobs and enriches **incrementally** (writing each contact and
bumping progress counters as it goes, isolating per-contact failures), and UI that
shows the `queued → enriching → ready` lifecycle with "X of Y contacts processed"
and a per-list failed count. Re-enable upload for the test-drive build.

## Definition of done

- [ ] New migration adds table `public.enrichment_jobs` (id, list_id fk→lists on
      delete cascade, storage_path, original_filename, status
      check('queued','running','succeeded','failed') default 'queued',
      total_contacts, processed_contacts, failed_contacts, error_detail,
      started_at, finished_at, created/updated_at + updated_at trigger, index on
      status). RLS enabled with the same "authenticated full access" policy as the
      other tables. Migration is **additive only** — no changes to existing tables.
- [ ] Same migration provisions a **private** Supabase Storage bucket
      `list-uploads` (via `storage.buckets` insert) so it's reproducible on `db reset`.
- [ ] `npm run db:types` regenerated → `packages/shared/src/database.types.ts` includes
      the new table (so web + worker typecheck against it).
- [ ] Upload route: writes the file to `list-uploads/<listId>/<safe-name>`, creates the
      placeholder `lists` row (as today), and inserts an `enrichment_jobs` row
      (status='queued', storage_path set). Upload works when enabled (see assumption 2);
      it no longer hard-403s for the test-drive build.
- [ ] `enrich.ts` exposes an importable per-record enrichment function (extract the
      existing `main()` record loop); the CLI path is unchanged and still writes its CSV.
- [ ] Worker (evolve `intake.ts` into a DB-queue poller): claims one queued job
      (flip to 'running', set started_at), downloads the file from Storage, normalizes
      records, sets total counters, then **per contact**: runs the existing provider
      waterfall, inserts one `contacts` row, increments `processed_contacts` (and
      `lists.enriched_contacts` when the record yielded email/phone/contact). A thrown
      error on one contact is caught, increments `failed_contacts`, and the job
      continues. On finish: job→'succeeded', list→'ready'. On fatal error: job→'failed'
      with `error_detail`. Single worker, sequential poll loop — no concurrency/retry.
- [ ] UI: upload re-enabled; each list shows the `queued → enriching → ready`
      lifecycle with "X of Y processed" and a per-list failed count, sourced from the
      latest `enrichment_jobs` row; the view auto-refreshes while any list is enriching.
- [ ] Railway worker deploy config committed (start script `npm run worker` +
      `railway.json`/`nixpacks.toml` or Dockerfile) and a deploy runbook (required env:
      SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, provider keys, poll interval) documented
      in `.agent/SUMMARY.md`. **Do NOT deploy** — provisioning/secrets/deploy are Zach's.
- [ ] Local end-to-end verified: `supabase db reset`, run `npm run web` + the worker,
      upload a small CSV (include one row engineered to fail a provider), watch progress
      advance and land 'ready' with the failure counted. Record the observed run in SUMMARY.
- [ ] `./gates.sh` passes in the worktree (lint `@abs/web` + `tsc` on both project configs).
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, assumptions encountered
      beyond this spec, the deploy runbook, and the drafted share-with-client message.
- [ ] STOP at the branch + preview. Do not merge, push to main, or deploy.

## Constraints

- Complete in a single pass. Don't ask clarifying questions — make the conservative
  call and record it in `.agent/SUMMARY.md`.
- Follow AGENTS.md. Minimal diff: **extract** the enrich loop, don't rewrite the
  waterfall; touch nothing unrelated.
- `createServiceClient` server-only — never import into a Client Component. A provider
  miss or missing key is a skip, never an error (existing waterfall contract).
- Do **not** expand the `lists.status` enum; surface job progress + failure via
  `enrichment_jobs`. Keep the migration additive & prod-safe — no destructive DDL.
- npm workspaces only (no pnpm/yarn). Typecheck via `./node_modules/.bin/tsc -p <cfg>`
  (npm exec mis-parses `-p`).
- Private Storage bucket; never commit generated PII (mockup/output).
- Out of scope (do not build): concurrency tuning, rate-limit optimization, retry
  sophistication. One sequential worker is correct for the test drive.
- If gates fail: fix from the output, retry ONCE, else stop and write the remaining
  failure to SUMMARY.
- Hard stop: no deploy/merge/push to main. Tier-A client work stops at branch + preview
  with a drafted client message.

## Canonical examples

- `apps/web/app/lists/actions.ts` (`assignRepAction`) — server action: 'use server',
  domain logic in lib/, revalidatePath, return `{ ok, error? }`.
- `apps/web/lib/lists.ts` / `apps/web/lib/reps.ts` — data-access via
  createServerClient (RLS) vs createServiceClient (server-only) split.
- `packages/enrichment/src/supabaseSync.ts` (`fillList`) — how contacts + counters
  currently get written; adapt to incremental per-contact writes for the worker path
  (keep `fillList`/`replaceList` for the manual import path).
- `packages/enrichment/src/intake.ts` — existing filesystem-queue worker loop
  (incl. `--watch`) to evolve into the DB-queue poller.
- `packages/enrichment/src/enrich.ts` `main()` record loop (~L408–476) — the loop to
  extract into a reusable exported function.
- `supabase/migrations/20260624000000_init.sql` — migration style: RLS enable +
  "authenticated full access" policy, `set_updated_at` trigger, index conventions.

## Assumptions (made by the spec-writer — review these first)

1. File transport → Supabase Storage private bucket `list-uploads` + Railway worker
   (Zach-confirmed this session). Bucket created in the migration; upload + worker use
   the service-role client, which bypasses Storage RLS.
2. Re-enabling upload → gate on a **dedicated** `NEXT_PUBLIC_UPLOAD_ENABLED` flag
   (default off) rather than flipping `NEXT_PUBLIC_DEMO_MODE`, so the test-drive build
   turns on upload without unhiding other demo-suppressed surfaces. Chosen because the
   deployed dashboard is a demo build and the existing 403/hide is keyed on DEMO_MODE.
3. List-level failure is surfaced via `enrichment_jobs` (processed/total/failed/
   error_detail); the `lists.status` enum is **not** expanded (no 'failed' value) to
   keep the migration additive and avoid disturbing the send/complete lifecycle.
4. Progress "X of Y" + per-list failed count are read from the latest `enrichment_jobs`
   row joined to the list; `lists.enriched_contacts` is still updated incrementally so
   existing consumers keep working.
5. Worker is a single sequential poller (evolve `intake.ts`); it claims a job by flipping
   status to 'running'. No concurrency/retry (ticket out-of-scope).
6. Railway provisioning, secrets, and the actual deploy are Zach's hands — the worker
   delivers deploy config + a runbook and STOPS (Tier-A hard stop).
7. The `enrich.ts` refactor extracts the record loop into an exported function reused by
   both the CLI and the worker; CLI CSV output is unchanged (minimal, reversible diff).
8. Incremental writes: the worker inserts each contact as it's enriched (not one bulk
   insert) so progress advances per contact; `fillList`/`replaceList` remain for the
   manual bulk-import path.
