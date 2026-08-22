# Spec: ABS / atlas-call-tracking

- Linear issue: https://linear.app/lysten/issue/LYS-502/atlas-calls-reporting
- Repo: ~/code/abs/enrichmentPipeline · module: repo root (changes in apps/web + supabase + packages/shared) · tier: A
- Routing: clarity=high (touch list below) blast=high (live-dial path + new migration) failure-cost=high (a silently missed call record or broken guard passes gates) → T3 + Codex review
- Branch: agent/abs-atlas-call-tracking
- Worktree root: /Users/zachburns/code/.worktrees/abs/atlas-call-tracking
- Base: origin/main @ eac230c (includes LYS-500's campaign-select call flow)

## Task

Track every Atlas call the tool places, prevent accidental double-calls to a contact unless a follow-up is intended, and add Atlas calls to the campaign report. Today `callList` (apps/web/lib/call.ts) discards `placeCall`'s return value, there is no calls table, and the report's honesty contract means calls can't appear there without a real data source — this task creates that source, mirroring how email sending records into `email_sends`.

## Definition of done

- [ ] New migration `supabase/migrations/20260817000000_atlas_calls.sql` (timestamped convention; latest on main is 20260804000000): `create table if not exists calls` mirroring `email_sends`'s shape (init.sql:75-96): `id uuid pk default gen_random_uuid()`, `contact_id uuid not null references contacts on delete cascade`, `list_id uuid not null references lists on delete cascade`, `campaign_id text not null`, `campaign_name text` (snapshot at call time), `to_phone text not null` (E.164 snapshot), `contact_name text` (snapshot), `atlas_ref text` (nullable, indexed, NOT unique — Atlas can return the literal 'queued'), `status text not null check (status in ('placed','failed'))`, `error_detail text`, `placed_at timestamptz`, `created_at timestamptz not null default now()`; indexes on `contact_id` and `list_id`; RLS enabled with the same "authenticated full access" policy shape as init.sql:99-114. Header comment `-- LYS-502: ...` + "additive only" note, per house style.
- [ ] `packages/shared/src/index.ts` gains a `Call` interface alongside `EmailSend` (~line 194).
- [ ] `callList` records every real dial attempt: in the per-contact try/catch (call.ts ~172-182), insert a `calls` row on success (`status:'placed'`, `atlas_ref` from `placeCall`'s return, `placed_at`) and on failure (`status:'failed'`, `error_detail`). Simulate mode inserts NOTHING (no real call happened). `resetList` (lib/send.ts ~520) also deletes the list's `calls` rows, matching its email_sends behavior.
- [ ] Double-call guard, mirroring the send convention (`sendList` is pending-only; follow-up is a separate explicit path — send.ts:289 and 389-394): `buildCallPreview` loads the list's existing `calls` rows and marks each target with `id`, `callCount`, `lastCalledAt` (extend `CallTarget`, call.ts:63) plus aggregate `alreadyCalled` on `CallPreview`. `callList` gains an explicit `allowRecall: boolean` (default false) and, when false, SKIPS contacts that already have a `status='placed'` call row for this list (counted separately in the result as `skippedAlreadyCalled`). The guard is presence-of-flag, NOT presence-of-contactIds — the segment "Atlas Call" button already passes explicit ids for first calls.
- [ ] Call modal (ListDetail.tsx): each already-called target row shows a chip like `☎ called {date}` (style after the `👁 Opened ×N` badge, ~line 532); above the confirm, a summary line in the send-modal convention (~658) reports `N already called — skipped`; and when any target was already called, an unchecked checkbox "Include N already-called contacts (follow-up call)" arms `allowRecall` for the run. Default run never re-dials.
- [ ] Report page gains a Calls section following the report's structural honesty pattern (`hasSends`, campaignReport.ts:59-61 / ReportView.tsx:147-176): `getCampaignReportData` (lib/lists.ts:240-273) adds a third parallel select of `calls(contact_id, status, campaign_name, placed_at)`; `lib/campaignReport.ts` (pure, I/O-free) gains `ReportCallRow`, a `hasCalls` flag, and metrics ONLY for what a calls row can source: calls placed, distinct contacts called, failed calls, last call date. ReportView renders the section with an amber "No calls placed yet" card when `hasCalls` is false, and a footnote bullet in "How these numbers are measured" (~220-227). NO talk-time, connect-rate, or outcome tiles — no data source exists for them (Atlas webhooks are a future task).
- [ ] NO live Atlas calls placed while implementing or verifying, and no Atlas management writes. Verify recording/guard logic locally against local Supabase (`supabase start && supabase db reset` applies migrations) in simulate mode plus reading the code paths; do not add a test runner (none exists).
- [ ] `./gates.sh` passes in the worktree (run from repo root).
- [ ] `/Users/zachburns/code/.worktrees/abs/atlas-call-tracking/.agent/SUMMARY.md` written: what changed, gate results, assumptions beyond this spec, and a drafted share-with-client message. That path is the WORKTREE ROOT, spelled absolutely on purpose (LYS-493).
- [ ] STOP at the branch. Do not merge, do not push, do not deploy, never run migrations against hosted Supabase.
- [ ] Final step, after everything above: **commit your work to the branch**, then run `~/code/agent-workflow/phase2-kit/bin/announce-done.sh abs/atlas-call-tracking finished` (or `gates-failed` after your one retry). A branch with uncommitted work is not done (LYS-482). Confirm both halves yourself first: `git log --oneline` shows your commit(s), and the SUMMARY.md path exists exactly as written.

## Constraints

- Complete this in a single pass; no clarifying questions — record conservative judgment calls in SUMMARY.md.
- Follow AGENTS.md. Expected surface: the new migration, `packages/shared/src/index.ts`, `apps/web/lib/call.ts`, `apps/web/lib/lists.ts`, `apps/web/lib/campaignReport.ts`, `apps/web/lib/send.ts` (resetList only), `apps/web/app/lists/[id]/callActions.ts`, `apps/web/app/lists/[id]/ListDetail.tsx`, `apps/web/app/lists/[id]/report/ReportView.tsx`. Nothing else.
- Do NOT touch SendGrid gating, auth/middleware, or existing migrations. Do NOT add dependencies. Do NOT commit anything under `**/data/`, `**/intake/`, `**/output/` (PII).
- Do NOT weaken any LYS-500 invariant: campaignId validation, fail-closed campaign fetch, API key server-only.
- If gates fail: fix from the output, retry ONCE, then stop and write the remaining failure to SUMMARY.md.

## Canonical examples

- `supabase/migrations/20260624000000_init.sql:75-114` — email_sends table + RLS policy: the exact shape `calls` mirrors.
- `apps/web/lib/send.ts:289, 363-373, 389-394, 493-502` — the record-every-attempt inserts and the first-touch-guard vs explicit-follow-up convention.
- `apps/web/lib/campaignReport.ts` + `apps/web/app/lists/[id]/report/ReportView.tsx:145-176` — the `hasSends` structural honesty pattern to clone as `hasCalls`.
- `apps/web/app/lists/[id]/ListDetail.tsx:532-533, 658-660` — the badge chip and skip-summary line styles.

## Assumptions (made by the spec-writer — review these first)

1. Call history is derived from the `calls` table (no `contacts.call_status` column) → calls volume is small, one extra per-list select is cheap, and it avoids rollup-consistency risk; the send flow's status column exists for idempotent batch resume, which calls don't need.
2. "Double calls" guard = skip already-called contacts by default with an explicit follow-up checkbox to include them → mirrors the send flow's pending-only default + explicit follow-up path, the repo's only re-touch convention.
3. Simulate-mode runs record nothing → no call happened; recording them would put fake data under the report.
4. Report metrics limited to placed/contacts/failed/last-date → the report's own honesty contract (only opens are real for email; calls now real via this table; outcomes still have no source).
5. No "Called" stat card on the list page → capture names the reporting page only; noted as a cheap follow-up.
6. `atlas_ref` nullable and non-unique → Atlas's documented response is inconsistent and can be the literal 'queued'.