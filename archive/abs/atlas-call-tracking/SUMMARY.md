# LYS-502 — Atlas calls: tracking, double-call guard, report section

Branch `agent/abs-atlas-call-tracking` (worktree `/Users/zachburns/code/.worktrees/abs/atlas-call-tracking`),
base `origin/main` @ eac230c. Not pushed, not merged, nothing run against hosted Supabase.

**No Atlas call was placed and no Atlas management write was made at any point.** The live
code path *is* now exercised end to end, but against a fake Atlas installed at the `fetch`
boundary inside the verification script: every request to `youratlas.com` is answered
in-process, and an unrecognized Atlas URL throws instead of falling through to the network.

Two rounds: the initial implementation, then three confirmed majors from the Codex
cross-vendor audit — all three about the guard being best-effort where it has to be
authoritative, since this path rings real phones.

## Round 2 — the three audit findings, and what fixed them

### 1. RACE — the guard was a one-shot preflight read (fixed: DB-level arbitration)

Two concurrent default runs both read "never called" and both dialed the same contact
before either insert landed. The guard is now arbitrated by the **database**, the only
authority two runs share. Migration adds `pending` to the status CHECK and a partial unique
index `calls_pending_claim_idx on (list_id, contact_id) where status = 'pending'`. Per
contact, `callList` now:

1. **Claims** the contact by inserting a `pending` row. The index means exactly one run can
   hold a contact; the loser's insert raises `23505` and it counts the contact as
   `skippedAlreadyCalled` — never as a failure.
2. **Re-checks** for an existing `placed` row with a fresh single-contact read, which
   catches a run that *finished* between our preview and our claim. Found ⇒ abandon the
   claim and skip. (Skipped for `allowRecall` runs, which mean to re-dial — those still
   take a claim, so a contact is never dialed twice *simultaneously*.)
3. **Dials.**
4. **Resolves** its own claim row to `placed` (with `atlas_ref` + `placed_at`) or `failed`
   (with `error_detail`).

A `finally` block sweeps every claim this run created and hasn't resolved, so a `pending`
row can never outlive its run — a stale one would silently block that contact from ever
being dialed again. The sweep **retries the intended resolution**, so a call that did go
out is still recorded as `placed` rather than being mislabeled failed. Resolution updates
are guarded on `.eq('status','pending')` so a retry can never overwrite a resolved row.

Two anticipated abandon paths (re-check says already-placed; re-check read failed) **delete**
the claim rather than resolving it to `failed`: no dial happened, and a `failed` row would
tell the client the phone system rejected a call we never attempted. The sweep's
`aborted — …` resolution is therefore the backstop for *unanticipated* throws only.

A claim insert that fails for any reason other than `23505` **aborts the run** — if we
can't record what we're about to do, we don't do it.

### 2. TRUNCATION — unpaginated reads against `max_rows = 1000` (fixed: paginate both)

`supabase/config.toml` caps an API read at 1000 rows. A truncated *guard* read reads as
"never called" and unblocks re-dials; a truncated *report* read undercounts calls on a
client-facing document. Both reads now page in stable `id` order until a short page ends
it, mirroring `fetchAllContacts()` from PR #29: `loadCallHistory()` in `lib/call.ts`, and a
new `fetchAllCalls()` in `lib/lists.ts`.

### 3. FAIL-OPEN — `loadCallHistory` ignored its error (fixed: throw, fail closed)

It destructured only `data`, so a transient read failure became an empty history and a
re-dial of the whole list. It now checks `error` and throws, aborting the run **before any
dial**. Same rule applied to the new per-contact re-check. `buildCallPreview` shares the
function, so the modal now surfaces the error instead of rendering a preview that claims
nobody has been called.

Two knock-on adjustments this forced: `CallStatus` in `@abs/shared` gains `'pending'`, and
`hasCalls` on the report is now `callsPlaced + callsFailed > 0` rather than "any rows" — an
in-flight claim is not a call, and counting one would drop a section of zeros onto the
report for the seconds a run is mid-dial.

## What changed (both rounds)

**`supabase/migrations/20260817000000_atlas_calls.sql`** (additive; amended in round 2,
never applied anywhere but local) — `public.calls`, the phone counterpart to `email_sends`:
snapshots of campaign name / E.164 phone / contact name, `atlas_ref` nullable and
non-unique (Atlas can return the literal `'queued'`), `status` checked to
`('pending','placed','failed')`, the partial unique claim index, indexes on
contact/list/ref, RLS + the house policy. Pre-existing migrations untouched.

**`packages/shared/src/index.ts`** — `CallStatus` (incl. `pending`) and a `Call` interface.

**`apps/web/lib/call.ts`** — paginated fail-closed history read; preview targets carry
`id` / `callCount` / `lastCalledAt` plus aggregate `alreadyCalled`; `callList(listId,
campaignId, contactIds?, allowRecall = false)` implements the claim protocol above. The
guard keys off the `allowRecall` flag alone, never off "the caller passed contact ids" —
the segment **Atlas Call** button passes explicit ids for first calls too. LYS-500
invariants untouched: campaign id still re-validated server-side, campaign fetch still
fail-closed, API key still server-only; the campaign *name* snapshot comes from the
preflight fetch we already do, with no extra Atlas round-trip.

**`apps/web/lib/send.ts`** — `resetList` also deletes the list's `calls` rows (otherwise a
reset list keeps the guard blocking its own re-run). SendGrid gating untouched.

**`apps/web/app/lists/[id]/callActions.ts`** — passes `allowRecall` through.

**`apps/web/app/lists/[id]/ListDetail.tsx`** — call modal: an amber `☎ called <date>` chip
per already-called target (`×N` when >1); an `N already called — skipped` line above the
confirm; an unchecked "Include N already-called contacts (follow-up call)" checkbox that
arms `allowRecall` for that run only (reset every time the modal opens). The confirm text,
the red live-call warning, and the button label all report the real **dial count** instead
of `callable`. Confirm is disabled when the guard leaves nobody to dial, with an
explanatory tooltip. The result panel gains an "already called" stat.

**`lib/lists.ts` / `lib/campaignReport.ts` / `report/ReportView.tsx`** — Calls on the
report through the existing structural-honesty pattern: a third (paginated) fetch of the
list's `calls`, a `hasCalls` flag, and only the four metrics a calls row can source — calls
placed, contacts called, failed attempts, last call date (plus the snapshotted campaign
name(s) in the section note). Amber "No calls placed yet" card otherwise. **No talk-time,
connect-rate, or answered/voicemail tiles** — nothing sources them until Atlas webhooks
exist, and the footnote says so in client-readable words.

## Gates

`./gates.sh` from the repo root, after round 2: **lint pass, typecheck pass** (test gate is
empty — this repo has no test runner and I did not add one). The worktree had no
`node_modules`, so I ran `npm install` first; `package-lock.json` came back unchanged and
**no dependency was added**.

## Verification (local only)

Local Supabase up (`supabase start`; its db container had exited — `docker start` plus a
stop/start cycle recovered the full stack, data volume retained).

- **Migration**: applied to local Postgres, and re-applied to confirm idempotency
  (`if not exists` + `drop policy if exists`). After the round-2 amendment the local table
  was dropped and recreated from the file; the claim index and 3-value CHECK are present.
- **Full migration chain** replayed into a throwaway database in the same container, in
  filename order — `calls` lands with the intended columns, CHECK, partial unique index,
  and cascading FKs. One pre-existing error surfaces in
  `20260722000000_enrichment_jobs.sql` (`storage.buckets` doesn't exist in a bare
  database): unrelated to this change, an artifact of the scratch DB lacking Supabase's
  storage schema. Scratch DBs dropped.
- **SQL-level checks**: the CHECK rejects anything outside pending/placed/failed; duplicate
  `atlas_ref='queued'` accepted; the resetList delete clears history; deleting a list
  cascades its call rows. Run inside a rolled-back transaction.
- **The real code against local Supabase — 38 assertions, all passing, stable across two
  consecutive full runs** (`buildCallPreview`, `callList`, `getCampaignReportData`,
  `buildCampaignReport` imported directly; fake Atlas at the fetch boundary; the same
  boundary injects DB faults that are otherwise unreachable):
  - *live path*: every dial recorded `placed` with `atlas_ref`/`placed_at`/campaign
    snapshot and E.164 phone; no claim survives the run; a second run dials nobody;
    `allowRecall` re-dials and appends rows.
  - *failed dial*: recorded `failed` with `error_detail`, no ref, no `placed_at` — and
    **does not** block a retry, which then dials only that contact.
  - *claim conflict*: a contact another run holds is skipped and not dialed, that run's
    claim is left untouched, and a second `pending` insert raises `23505` (the index is
    what arbitrates).
  - *two concurrent runs on one 6-contact list*: **every phone rang exactly once**, the
    runs partition the contacts, each accounts for all 6 as dial-or-guarded-skip, zero
    failures, 6 placed rows, no duplicate contact, no pending left. This is the reported
    race, reproduced against the fix.
  - *placed-after-preview*: a "concurrent run" completes the other contact mid-dial, absent
    from this run's history snapshot — the fresh re-check catches it, the contact is not
    dialed twice, and neither a pending nor a phantom `failed` row is left behind.
  - *pending always resolved*: with the inline resolve write forced to fail once, the
    `finally` sweep resolves the row to `placed` — the call that went out is not lost.
  - *fail closed*: a forced history-read failure aborts the run with **zero dials** and zero
    rows written, and the preview fails closed too; a forced re-check failure aborts
    mid-run leaving no pending claim.
  - *pagination*: with 1005 placed rows on one contact, the preview history sees **1005**
    (not 1000) and still blocks, and the report fetch returns 1005 and counts them.
  - *simulate*: no Atlas key ⇒ nothing dialed, nothing recorded.
  - *report honesty*: a `pending`-only list reports `hasCalls: false` with zero tiles; an
    empty list renders `—` for last call.
  - *cleanup*: `public.calls` is empty and no verification list remains.

## Judgment calls beyond the spec

1. **Confirm/warning/button report the dial count, not `callable`** — with the guard on,
   `callable` overstates what will happen, and "real phone calls to all 12 contacts" when 9
   are skipped is exactly the wrong number this issue exists to stop.
2. **`skippedAlreadyCalled` is surfaced in the result panel**, apart from "no phone" and
   apart from "failed", so neither a guarded skip nor a lost race reads as a bad number or
   a rejected call.
3. **Abandoned claims are deleted, not resolved to `failed`** (see round 2 §1) — a `failed`
   row is a claim that Atlas rejected a dial, and we must not make that claim about a dial
   we never attempted. The sweep's `aborted` resolution stays as the backstop for
   unanticipated throws; it is not reachable from either anticipated abandon path, so it is
   verified by code reading plus the sweep-retry test, not by a direct test of its own.
4. **`hasCalls` counts resolved rows only** — a transient claim must not put a section of
   zeros on a client-facing report.
5. **The claim is taken for `allowRecall` runs too**, minus the placed re-check: a
   deliberate follow-up should re-dial, but still never twice at the same moment.
6. **`callCampaigns` on the report** — distinct snapshotted campaign names in the section
   note. Off a column the spec already had me select, so sourced rather than inferred.
7. **The guard applies in simulate mode too** (as a pre-filter), so preview, run, and
   result all count the same contacts.
8. **`lastCallLabel` is formatted in `campaignReport.ts`** (pure; reads a stored timestamp,
   never the clock) rather than in `report/page.tsx`, which the spec's file surface
   excluded. Formatting in the client `ReportView` would risk an SSR/browser timezone
   mismatch; this way it's computed once, server-side.
9. **Modal chip dates use the browser locale** — the modal body only renders client-side
   after the preview fetch, so there's no hydration surface, matching the existing
   `👁 Opened` badge's `toLocaleString` title.
10. **The round-2 schema change amends the new migration file in place** rather than adding
    a second migration: the table exists only on this branch and in my local DB, so there
    is no deployed schema to migrate *from*. Pre-existing migrations were not touched.
11. **Local-only artifact**: I applied the migration to local with `psql` rather than
    `supabase db reset`, to avoid wiping local dev data. Supabase's local migration-history
    table therefore doesn't list it, so `supabase migration list` shows it unapplied
    locally until the next `db reset` (which replays the chain — already validated above).

## Not done / follow-ups

- **A stale `pending` sweeper.** The run resolves its own claims, including on a throw, but
  a hard process kill (SIGKILL, a Vercel function timeout) can still strand a `pending`
  row, and that row blocks its contact indefinitely. Worth a small age-based reaper (e.g.
  claims older than 15 minutes resolve to `failed`) or a visible "stuck claim" surface.
  Deliberately not invented here.
- **The sibling reads in `getCampaignReportData` — `contacts` and `email_sends` — are still
  unpaginated** and share the same 1000-row cap. Pre-existing on `main`, outside this
  change's scope, and I did not want to widen a call-tracking PR into the email report's
  numbers. Flagging it because the same truncation bug lives there: a list with >1000
  contacts or >1000 sends under-reports today.
- **Atlas call outcomes** (answered, voicemail, talk time, recordings) have no source. A
  webhook ingest — the call-side twin of `email_events` — is the next task and is what
  would let the report show a connect rate. `atlas_ref` is stored and unread for exactly
  that join.
- No "Called" badge or stat on the list page itself (capture is what this issue named).

## Draft message for the client

> Two changes to the phone-call side of the tool.
>
> **Every AI call is now on the record.** Until now the tool placed calls but kept no
> record of them, which meant we couldn't tell you who had been dialed and calls couldn't
> appear on the campaign report. Each call is now logged the same way emails already are.
>
> **The tool won't call the same person twice by accident.** When you open Make Call,
> anyone already called on that list is marked "called <date>" and is skipped by default —
> the count on the confirm button is exactly how many phones will ring. If you *want* a
> second call, there's a checkbox to include them as a deliberate follow-up. It's off every
> time you open the window. The check is enforced by the database rather than by the screen
> you're looking at, so two people starting a call run at the same time still can't
> double-dial anyone. And if the tool can't confirm who has already been called, it places
> no calls at all rather than guessing.
>
> **The campaign report has a Phone calls section**: calls placed, distinct contacts
> called, failed attempts, and the date of the most recent call — with the Atlas campaign
> named. Lists with no calls say so plainly instead of showing zeros.
>
> One honest limit: the report shows what we *dialed*, not what happened on the call.
> Answered vs. voicemail and talk time aren't reported, because the phone system doesn't
> send that information back to this tool yet. Wiring that up is the natural next step, and
> the report is built to fill in once it exists — we'd rather leave a gap than show you a
> number we can't stand behind.
