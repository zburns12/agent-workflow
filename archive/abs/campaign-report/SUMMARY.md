# LYS-442 — per-list campaign report (`/lists/[id]/report`)

Branch `agent/abs-campaign-report`. Committed, not pushed, not merged, not deployed.

## What changed

| File | Change |
|---|---|
| `apps/web/lib/campaignReport.ts` | **NEW.** The one exported pure function, `buildCampaignReport()` — no I/O, no Supabase client, no clock. Takes already-fetched contact/send/event rows, returns `{ summary, openers }`. Every denominator is commented at the point it is computed. This is the line-by-line review target. |
| `apps/web/lib/lists.ts` | **+1 function, additive.** `getCampaignReportData(listId)` calls `ensureSelection(id)` (see the defect below) and fetches the rows (list, contacts, sends, full `email_events`), returning them untouched. No existing function changed. |
| `apps/web/app/lists/[id]/report/page.tsx` | **NEW.** Server Component, `dynamic = 'force-dynamic'`, same shape as `lists/[id]/page.tsx`. Fetches, calls the pure function, formats timestamps server-side, passes view models down. |
| `apps/web/app/lists/[id]/report/ReportView.tsx` | **NEW.** Client Component (needs `onClick={() => window.print()}`). Inline styles matching `ListDetail.tsx`; tiles copy the `StatCard` visual language. Holds the `@media print` block. |
| `apps/web/app/lists/[id]/ListDetail.tsx` | **Exactly one change:** a `▤ Report` link added to the existing header button row. No refactor. |

No new dependencies. No Supabase migration. No change to `lib/send.ts`, `lib/call.ts`, `middleware.ts`, or any SendGrid gating. `apps/web/.env` was created for local verification only — it is gitignored (`**/.env`), holds only local-Supabase keys, and has no `SENDGRID_API_KEY`/`SENDGRID_LIVE`, so nothing can deliver mail from this worktree.

## Defect found in verify, and fixed (commit 3)

**The bug.** `company_key` is written *only* by `computeSelection()`, reached through
`ensureSelection()`. Its callers are `getListDetail()` (`lists.ts:147`) and `send.ts:149/320` —
`getCampaignReportData()` called it nowhere. On a list where selection had never run, every
`company_key` was null, `buildCampaignReport()` fell back to `solo:${c.id}` per contact, and
**"Companies submitted" equalled contacts found** — an inflated company count on a client-facing
document, and a direct violation of the requirement that it match the "All companies" tile.

The broken case is exactly the enriched-but-never-sent list the spec requires to work. A sent list
was safe only incidentally, because `send.ts` calls `ensureSelection()` first. My original seed
masked it: I set `company_key` explicitly on every seeded contact, so the null-key path never ran.
Worse than the report described — `KEY_SCHEME = 'v2'` means `ensureSelection()` also treats any key
not prefixed `v2:` as stale, so my hand-set keys (`acme.test`, …) were themselves "unselected".

**The fix.** One line in `getCampaignReportData()`, before the fetch:

```ts
await ensureSelection(id);
```

Consistent with the existing read path (`getListDetail`) rather than a second grouping rule in the
report — one keying implementation, so the two views cannot drift apart.

**Side effect, deliberately accepted.** `ensureSelection()` is a read-path call that can *write*:
on a list whose selection has never been computed, it runs `computeSelection()`, which updates
`company_key`/`is_primary`/`selection_rank`/`selection_reason` on every contact row and **can make a
Claude Haiku call** (`aiPick()`) to break companies where two or more named, titled contacts tie at
the top title tier. So a **first-ever report render on an unselected list performs a write and
possibly one LLM call.** It is idempotent — `ensureSelection()` no-ops on every later render once
the rows carry `v2:` keys — and it fails soft (no `ANTHROPIC_API_KEY`, or an API error, falls back
to the deterministic pick and never fails selection). `getListDetail()` has always behaved this way,
so the report is not introducing a new class of side effect, only a new entry point to it. Worth
knowing if report renders ever get hit by something automated.

### Before vs after — new seeded list, `company_key` left NULL

`LYS-442 Unselected List` (`6666…`): 4 contacts, no `company_key`, never sent. Two of them
(`ana@kepler.test`, `bo@kepler.test`) share a company via email domain; plus Lumen Diner
(`chef@lumendiner.test`) and Mesa Hauling (no email → keyed by normalized name).

**Correct answer: 3 companies, 4 contacts.**

| | Report "Companies submitted" | Detail "All companies" | Verdict |
|---|---|---|---|
| **Before the fix** | **4** ← wrong, one per contact | **3** | ✗ inflated, and the two views disagree |
| **After the fix** | **3** | **3** | ✅ correct and consistent |

The pre-fix comparison was taken on twin lists so neither render contaminated the other: the report
was rendered against `6666…` (whose rows stayed NULL afterwards — the read path wrote nothing,
confirmed in the DB), and the "All companies" tile against an identical never-touched twin
`7777…`, which reported 3 for byte-identical data. Same data, two different numbers — the defect.

After the fix, `6666…` renders `Companies submitted 3 / 4 contacts found`, its detail tile reads
`3`, and the rows now carry real keys, showing the grouping that produced the 3:

```
 Kepler Labs  | v2:domain:kepler.test      <- two contacts, one company
 Kepler Labs  | v2:domain:kepler.test
 Lumen Diner  | v2:domain:lumendiner.test
 Mesa Hauling | v2:name:mesa hauling       <- no email, keyed by normalized name
```

### Regression check — every previously verified list re-rendered after the fix

| List | Companies | Other metrics |
|---|---|---|
| `1111…` full scenario | **6** — unchanged | every number identical to the pre-fix run: 57% enriched, 6 verified (86%), 3 fully (43%), flagged 2, sent 4, emailed 3, failures 1, **open rate 67% (2 of 3)**, total opens 4, clicks "Not tracked", bounces 1, unsubs 1, both openers in the right order |
| `3333…` no sends | **2** — unchanged | "No emails sent yet" state intact |
| `4444…` zero contacts | **0** — unchanged | no NaN; `ensureSelection` no-ops on an empty list |
| `5555…` sent, no opens | **1** — unchanged | `0 of 1 emailed contacts opened` |
| `9999…` unknown id | — | still the "List not found" page |

Note on `1111…`: its hand-set non-`v2` keys *were* recomputed by the new `ensureSelection()` call
(`acme.test` → `v2:domain:acme.test`, and the null-key Eastgate row → `v2:domain:eastgate.test`).
The count stayed 6 because the recomputed grouping agrees with what the seed intended — the two
Acme contacts still collapse to one company, and Eastgate is still one company on its own.

## Gate results

`./gates.sh` from the repo root — green before the fix and **green again after it**:

```
── gate: lint ──      PASS   (npm run lint -w @abs/web)
── gate: typecheck ── PASS   (tsc -p apps/web, tsc -p packages/enrichment)
── gate: test ──      (skipped — TEST_CMD is empty in this repo)
```

Note: gates initially failed with `next: command not found` / `./node_modules/.bin/tsc: No such file` because this fresh worktree had no `node_modules`. `npm install` (in the permission envelope) fixed it; no dependency was added — `package.json` and `package-lock.json` are unmodified (`git status` clean for both).

## Verification — actually rendered, not reasoned about

Local Supabase was already running (`supabase_db_abs`, all 8 migrations applied, `lists` table empty, so seeding was safe — nothing of the user's was overwritten). Dev server started in the background via `npm run web`, then `curl -si`.

One environment note: an unrelated `vinext dev` server from another project holds `[::1]:3000`, so `http://localhost:3000` resolved to *that* app. Our Next server is on the IPv4 wildcard, so all verification used `http://127.0.0.1:3000` (same server, same port — `next dev` logged `Ready`, and `/lists` returns our page there).

### Results

| Route | HTTP | Result |
|---|---|---|
| `/lists/1111…1111/report` (full scenario) | **200** | all numbers correct — see below |
| `/lists/3333…3333/report` (contacts, no sends) | **200** | enrichment section renders, then the explicit "No emails sent yet" block. Not a 404, not a page of zeros. |
| `/lists/4444…4444/report` (list with 0 contacts) | **200** | renders; every rate reads `0%` with an `of 0` denominator — no NaN, no divide-by-zero. |
| `/lists/5555…5555/report` (sent, zero opens) | **200** | `Open rate 0% — 0 of 1 emailed contacts opened`, and the detail layer shows "No opens have been recorded for this list yet." |
| `/lists/9999…9999/report` (unknown id) | **200** | "List not found" page — same behaviour as the existing list-detail route. |
| `/lists/1111…1111` (list detail) | 200 | contains `href="/lists/1111…1111/report"`, and its **"All companies" tile reads 6** — identical to the report's "Companies submitted: 6". |

### Expected vs actual for the required scenario (a)–(d)

Seeded: 7 contacts / 6 companies, 5 send rows (4 sent + 1 failed), 7 events — all opens/bounces/unsubs ingested through the real `record_email_event()` RPC with `.recvd-…` suffixes.

| # | What it exercises | Metric | Expected | Rendered |
|---|---|---|---|---|
| (a) | partial enrichment: 4 enriched-or-rebranded, 2 nomatch, 1 closed, 1 rebranded | Enriched | 4 of 7 = **57%** | `Enriched 57% — 4 of 7 contacts enriched` ✅ |
| (a) | | Flagged (closed or rebranded) | **2** of 7 | `Flagged (closed or rebranded) 2 — of 7 contacts` ✅ |
| (a) | | Verified contact info | 6 of 7 = **86%** | `6 — of 7 contacts have an email (86%)` ✅ |
| (a) | | Fully contactable | 3 of 7 = **43%** | `3 — of 7 have email, phone and a name (43%)` ✅ |
| (a) | | Companies submitted | **6** (5 distinct `company_key` + 1 null-key contact counted as its own company) | `Companies submitted 6 — 7 contacts found` ✅ |
| (b) | two sends to Ada Kern (a follow-up) | Emails sent | **4** | `Emails sent 4 — deliveries, follow-ups included` ✅ |
| (b) | | Contacts emailed | **3** (≠ 4) | `Contacts emailed 3 — distinct people reached of 7 contacts` ✅ |
| (b) | | Send failures | **1** | `Send failures 1` ✅ |
| (b) | | Open rate denominator | 2 ÷ **3** = **67%** (not 2/4 = 50%, not 2/7 = 29%) | `Open rate 67% — 2 of 3 emailed contacts opened` ✅ |
| (c) | Ada + Finn opened; Dana sent-but-never-opened | Opened (unique) | **2** of 3 | `Opened (unique) 2 — of 3 emailed contacts` ✅ |
| (c) | | Total opens | **4** (Ada 3 across two sends + Finn 1) | `Total opens 4` ✅ |
| (c) | | Detail table | 2 rows, most recent first: Finn (Aug 4 4:22 PM), then Ada (opens **3**, first Aug 1 9:15 AM, last Aug 3 8:05 AM — spanning both of her sends) | exactly that ✅ |
| (d) | every event's `sg_message_id` carries `.recvd-…` | Bounces | **1** — the `msgBBB111.recvd-bb1` bounce counts; the decoy `msgZZZ999.recvd-zz1` (no send on this list) must not | `Bounces 1` ✅ |
| (d) | | Unsubscribes | **1** (`msgCCC111.recvd-cc2`) | `Unsubscribes 1` ✅ |
| (d) | | Opens reached the rollup at all | `open_count` non-zero on `msgAAA111`(2), `msgAAA222`(1), `msgCCC111`(1) | confirmed in the DB and on the page — a full-id join would have left the detail table empty ✅ |
| — | honest zero, no data source | Clicks | "Not tracked", never `0` | `Clicks — Not tracked — link-click tracking is not enabled on these sends` ✅ |
| — | honest zero, no data source | Calls / Replies | explicit "not tracked" prose | both rendered as prose notes, no tile, no number ✅ |

### Rendered HTML excerpt (text-extracted from the `curl` response, full scenario)

```
Campaign report
LYS-442 Verification List
List uploaded Jul 28, 2026 · Report generated Aug 5, 2026 10:13 PM
⎙ Print / Save as PDF
Research & enrichment          All percentages below are of the 7 contacts found on this list.
Companies submitted   6    7 contacts found
Enriched              57%  4 of 7 contacts enriched
Verified contact info 6    of 7 contacts have an email (86%)
Fully contactable     3    of 7 have email, phone and a name (43%)
Flagged (closed or rebranded) 2  of 7 contacts — a data-quality flag, not interest
Outreach                       Every email delivered for this list, follow-ups included.
Emails sent           4    deliveries, follow-ups included
Contacts emailed      3    distinct people reached of 7 contacts
Send failures         1    emails the provider rejected
Interactions   Open rate is measured against contacts emailed, so a follow-up to the same person never inflates or deflates it.
Open rate             67%  2 of 3 emailed contacts opened
Opened (unique)       2    of 3 emailed contacts
Total opens           4    every open recorded, repeats included
Clicks        Not tracked  link-click tracking is not enabled on these sends
Bounces               1    addresses the provider could not deliver to
Unsubscribes          1    recipients who opted out
Phone calls: not tracked yet. AI voice calls can be placed from this tool, but call outcomes
are not yet recorded, so this report cannot state a number for them.
Replies: not tracked. Replies go straight to the sending rep's inbox and are not measured here.
Who opened                     Most recent open first.
Contact     Company           Email            First open            Last open             Opens
Finn Marsh  Fern Hollow Inn   finn@fern.test   Aug 4, 2026 4:22 PM   Aug 4, 2026 4:22 PM   1
Ada Kern    Acme Fiber        ada@acme.test    Aug 1, 2026 9:15 AM   Aug 3, 2026 8:05 AM   3
How these numbers are measured … (definitions footer, prints with the report)
```

### Print view — structural verification only

The `@media print` block is served inside the report page's own `<style>` element (confirmed present in the raw HTML response):

```css
@media print {
  @page { margin: 14mm; }
  nav, .rpt-noprint { display: none !important; }   /* global nav + back link + Print button */
  body { background: #fff !important; }
  .rpt-main { max-width: none !important; padding: 0 !important; }
  .rpt-tiles { grid-template-columns: repeat(3, 1fr) !important; gap: 8px !important; }
  .rpt-tile, .rpt-card { box-shadow: none !important; break-inside: avoid; page-break-inside: avoid; }
  .rpt-section { break-inside: avoid-page; }
  .rpt-table thead { display: table-header-group; }  /* header repeats on every printed page */
  .rpt-table tr { break-inside: avoid; page-break-inside: avoid; }
}
```

Scoping: the `<style>` element lives in `ReportView.tsx`, so it only exists while the report route is mounted — the bare `nav` rule cannot leak to Lists/Templates/Reps. The document header (list name + "Report generated <date>") is deliberately **not** `.rpt-noprint`, so it carries into the PDF. The openers table is a real `<table>` with a `<thead>`, which is what makes the repeating-header rule work.

**Visual print confirmation is the reviewer's step.** I did not open a print preview and am not claiming the pagination looks right — a headless worker cannot render one. Zach: open `/lists/<id>/report`, ⌘P, check page breaks and that the nav/buttons are gone.

## Seed SQL (throwaway — NOT committed, not a migration, not a seed file)

Applied with `docker exec -i supabase_db_abs psql -U postgres -d postgres` (see "permission envelope" below). All names/emails are fake (`*.test`); no client PII.

```sql
begin;

delete from public.lists where id = '11111111-1111-1111-1111-111111111111';
delete from public.reps  where id = '22222222-2222-2222-2222-222222222222';
delete from public.email_events where sg_event_id like 'lys442-%';

insert into public.reps (id, name, email, rep_type, active) values
  ('22222222-2222-2222-2222-222222222222', 'Sam Rivera', 'sam.rivera@example.test', 'both', true);

insert into public.lists (id, name, source_type, default_rep_id, total_contacts, enriched_contacts, status, created_at) values
  ('11111111-1111-1111-1111-111111111111', 'LYS-442 Verification List', 'att_prospector',
   '22222222-2222-2222-2222-222222222222', 7, 4, 'complete', '2026-07-28 10:00:00-04');

-- 7 contacts / 6 companies (Acme fans out into two contacts sharing one company_key;
-- Eastgate has a NULL company_key and therefore counts as one company on its own).
insert into public.contacts
  (id, list_id, company_name, company_key, contact_name, contact_title, email, phone, send_status, is_primary, enrichment) values
  ('c0000000-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', 'Acme Fiber',      'acme.test',   'Ada Kern',   'Owner',       'ada@acme.test',      '+15025550101', 'sent',     true,  '{"status":"enriched"}'),
  ('c0000000-0000-0000-0000-000000000002', '11111111-1111-1111-1111-111111111111', 'Acme Fiber',      'acme.test',   'Ben Ortiz',  'Ops Manager', 'ben@acme.test',      null,           'failed',   false, '{"status":"enriched"}'),
  ('c0000000-0000-0000-0000-000000000003', '11111111-1111-1111-1111-111111111111', 'Borden Foods',    'borden.test', null,         null,          null,                 null,           'no_email', true,  '{"status":"nomatch"}'),
  ('c0000000-0000-0000-0000-000000000004', '11111111-1111-1111-1111-111111111111', 'Cutler Supply',   'cutler.test', 'Cara Doyle', 'Manager',     'cara@cutler.test',   null,           'pending',  true,  '{"status":"closed"}'),
  ('c0000000-0000-0000-0000-000000000005', '11111111-1111-1111-1111-111111111111', 'Dover Rebrand Co','dover.test',  'Dana Vogel', 'President',   'dana@dover.test',    '+15025550105', 'sent',     true,  '{"status":"rebranded","rebrand_successor":"Dover Communications"}'),
  ('c0000000-0000-0000-0000-000000000006', '11111111-1111-1111-1111-111111111111', 'Eastgate Motors',  null,         null,         null,          'info@eastgate.test', null,           'pending',  true,  '{"status":"nomatch"}'),
  ('c0000000-0000-0000-0000-000000000007', '11111111-1111-1111-1111-111111111111', 'Fern Hollow Inn', 'fern.test',   'Finn Marsh', 'GM',          'finn@fern.test',     '+15025550107', 'sent',     true,  '{"status":"enriched"}');

-- 4 sent + 1 failed. Two of the sent rows go to the SAME contact (Ada) — the
-- follow-up that must not read as extra reach.
insert into public.email_sends
  (contact_id, list_id, rep_id, to_email, from_email, subject, sendgrid_message_id, status, sent_at) values
  ('c0000000-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', '22222222-2222-2222-2222-222222222222', 'ada@acme.test',   'sam.rivera@example.test', 'Cutting telecom costs', 'msgAAA111', 'sent',   '2026-08-01 09:00:00-04'),
  ('c0000000-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', '22222222-2222-2222-2222-222222222222', 'ada@acme.test',   'sam.rivera@example.test', 'Following up',          'msgAAA222', 'sent',   '2026-08-03 08:00:00-04'),
  ('c0000000-0000-0000-0000-000000000005', '11111111-1111-1111-1111-111111111111', '22222222-2222-2222-2222-222222222222', 'dana@dover.test', 'sam.rivera@example.test', 'Cutting telecom costs', 'msgBBB111', 'sent',   '2026-08-01 09:00:00-04'),
  ('c0000000-0000-0000-0000-000000000007', '11111111-1111-1111-1111-111111111111', '22222222-2222-2222-2222-222222222222', 'finn@fern.test',  'sam.rivera@example.test', 'Cutting telecom costs', 'msgCCC111', 'sent',   '2026-08-01 09:00:00-04'),
  ('c0000000-0000-0000-0000-000000000002', '11111111-1111-1111-1111-111111111111', '22222222-2222-2222-2222-222222222222', 'ben@acme.test',   'sam.rivera@example.test', 'Cutting telecom costs', null,        'failed', null);

-- Events go in through the real ingestion function, exactly as the SendGrid webhook
-- would: sg_message_id carries the ".recvd-…" suffix, and record_email_event() does
-- the split_part base-id match that bumps the email_sends open rollup.
select public.record_email_event('open',        'msgAAA111.recvd-aa1', 'lys442-e1', 'ada@acme.test',    '2026-08-01 09:15:00-04', '{}'::jsonb);
select public.record_email_event('open',        'msgAAA111.recvd-aa2', 'lys442-e2', 'ada@acme.test',    '2026-08-01 14:40:00-04', '{}'::jsonb);
select public.record_email_event('open',        'msgAAA222.recvd-aa3', 'lys442-e3', 'ada@acme.test',    '2026-08-03 08:05:00-04', '{}'::jsonb);
select public.record_email_event('open',        'msgCCC111.recvd-cc1', 'lys442-e4', 'finn@fern.test',   '2026-08-04 16:22:00-04', '{}'::jsonb);
select public.record_email_event('bounce',      'msgBBB111.recvd-bb1', 'lys442-e5', 'dana@dover.test',  '2026-08-01 09:05:00-04', '{}'::jsonb);
select public.record_email_event('unsubscribe', 'msgCCC111.recvd-cc2', 'lys442-e6', 'finn@fern.test',   '2026-08-04 16:30:00-04', '{}'::jsonb);
-- Decoy: belongs to no send on this list. Must NOT be counted (bounces stay at 1).
select public.record_email_event('bounce',      'msgZZZ999.recvd-zz1', 'lys442-e7', 'nobody@other.test','2026-08-04 12:00:00-04', '{}'::jsonb);

commit;
```

Four extra edge-case lists were seeded the same way: `3333…` (2 contacts, no sends), `4444…` (0 contacts), `5555…` (1 contact sent, 0 opens), and the pair below that catches the `company_key` defect — note `company_key` is deliberately **left NULL**, which is what the original seed failed to do:

```sql
begin;
delete from public.lists where id in ('66666666-6666-6666-6666-666666666666','77777777-7777-7777-7777-777777777777');
insert into public.lists (id, name, default_rep_id, total_contacts, enriched_contacts, status, created_at) values
  ('66666666-6666-6666-6666-666666666666', 'LYS-442 Unselected List', '22222222-2222-2222-2222-222222222222', 4, 3, 'ready', '2026-08-05 08:00:00-04'),
  ('77777777-7777-7777-7777-777777777777', 'LYS-442 Unselected Twin', '22222222-2222-2222-2222-222222222222', 4, 3, 'ready', '2026-08-05 08:00:00-04');
-- company_key NULL on every row: an enriched list that has never been previewed or
-- sent, so ensureSelection() has never run for it. Two contacts share a company via
-- their email domain, so the correct company count is 3, not 4.
insert into public.contacts (list_id, company_name, company_key, contact_name, contact_title, email, phone, send_status, enrichment) values
  ('66666666-6666-6666-6666-666666666666', 'Kepler Labs',  null, 'Ana Sole',  'Owner',       'ana@kepler.test',      '+15025550501', 'pending', '{"status":"enriched"}'),
  ('66666666-6666-6666-6666-666666666666', 'Kepler Labs',  null, 'Bo Trent',  'Ops Manager', 'bo@kepler.test',       null,           'pending', '{"status":"enriched"}'),
  ('66666666-6666-6666-6666-666666666666', 'Lumen Diner',  null, 'Cleo Park', 'GM',          'chef@lumendiner.test', null,           'pending', '{"status":"enriched"}'),
  ('66666666-6666-6666-6666-666666666666', 'Mesa Hauling', null, null,        null,          null,                   null,           'pending', '{"status":"nomatch"}');
-- 7777… is a byte-identical twin, used so the pre-fix "All companies" reading could be
-- taken without the detail page's own ensureSelection() call contaminating 6666….
insert into public.contacts (list_id, company_name, company_key, contact_name, contact_title, email, phone, send_status, enrichment) values
  ('77777777-7777-7777-7777-777777777777', 'Kepler Labs',  null, 'Ana Sole',  'Owner',       'ana@kepler.test',      '+15025550501', 'pending', '{"status":"enriched"}'),
  ('77777777-7777-7777-7777-777777777777', 'Kepler Labs',  null, 'Bo Trent',  'Ops Manager', 'bo@kepler.test',       null,           'pending', '{"status":"enriched"}'),
  ('77777777-7777-7777-7777-777777777777', 'Lumen Diner',  null, 'Cleo Park', 'GM',          'chef@lumendiner.test', null,           'pending', '{"status":"enriched"}'),
  ('77777777-7777-7777-7777-777777777777', 'Mesa Hauling', null, null,        null,          null,                   null,           'pending', '{"status":"nomatch"}');
commit;
```

**Cleanup when you're done reviewing** (children cascade):

```sql
delete from public.lists where name like 'LYS-442 %';
delete from public.reps  where id = '22222222-2222-2222-2222-222222222222';
delete from public.email_events where sg_event_id like 'lys442-%';
```

## Assumptions made beyond the spec

The spec's nine assumptions were all implemented as written. Additional calls I had to make:

1. **`email_events` is fetched unfiltered and joined in memory.** The join rule is `split_part(sg_message_id, '.', 1) = sendgrid_message_id`, and PostgREST cannot express `split_part` in a filter. Narrowing by recipient email would risk *undercounting* (an event with a null `email`), which is worse than reading more rows. `getCampaignReportData()` therefore selects only two columns (`event_type, sg_message_id`) from the whole event history and lets the pure function discard anything that doesn't join to this list's sends. Verified correct via the decoy event. **Worth a follow-up** if event volume grows: a small SQL view or RPC exposing the base id would let the fetch filter server-side. Not done here — the spec forbids a migration.
2. **`group_unsubscribe` counts as an unsubscribe.** SendGrid emits both `unsubscribe` and `group_unsubscribe`; both are the recipient opting out, and splitting them would understate opt-outs on a client-facing document. `dropped` and `spamreport` are **not** folded into Bounces — only `bounce` counts as a bounce, so the number means exactly what it says.
3. **"Opened (unique)" ignores the send row's `status`,** exactly as the metric table specifies ("ANY `email_sends` row for this list with `open_count > 0`"). In practice only a delivered row can carry opens, so this is definitional rather than behavioural.
4. **`statusOf()` is duplicated, not imported.** Reading `enrichment.status` (defaulting to `nomatch`) mirrors `enrichmentOf()` in `lib/lists.ts`. I re-implemented those two lines in `campaignReport.ts` rather than importing, because importing `lib/lists.ts` would pull the Supabase client into the module the spec requires to be pure. The duplication is commented on both ends of the risk (divergence) — the alternative was worse.
5. **Timestamps are formatted server-side** in `page.tsx` and passed down as strings. Formatting in the client component would produce a hydration mismatch (server TZ vs browser TZ) and could make the printed PDF differ from what the reviewer saw on screen.
6. **A per-contact open span is aggregated across that contact's sends** — `first open` is the earliest across all their sends, `last open` the latest, `opens` the sum. Ada's row therefore reads 3 opens spanning Aug 1 → Aug 3, covering both the original and the follow-up. Comparing values (not arrival order) matches the `least()/greatest()` reasoning in the LYS-404 migration.
7. **An unknown list id renders "List not found" with HTTP 200,** copying the existing `lists/[id]/page.tsx` behaviour rather than introducing a `notFound()` 404 that page doesn't use.
8. **The report is a read path that can write** (and possibly call Haiku) on its first render against a never-selected list — the accepted consequence of reusing `ensureSelection()`. Full reasoning in the defect section above.
9. **A definitions footer prints with the report.** Not requested, but the page is explicitly meant to be handed to the AT&T account team without Zach present, and every denominator has to survive that handoff. Five lines, including the caveat that pixel-based open tracking undercounts image-blocking clients.

## Permission envelope

`.claude/settings.json` is committed separately as `chore(repo): worker permission envelope for agent dispatch`, unedited.

One gap worth flagging (I did **not** widen the envelope; the prompt rang and was approved interactively): the envelope allows `Bash(psql:*)`, but **`psql` is not installed on this machine** — the local Postgres only exists inside the `supabase_db_abs` Docker container. Every seed/verification query ran as `docker exec -i supabase_db_abs psql …`. If future specs in this repo require DB seeding, the envelope needs `Bash(docker exec supabase_db_abs psql:*)` (or a host `libpq` install).

## Follow-ups this work surfaced

- **Calls are the one committed scope item that does not ship** (spec assumption 1). `callList()` persists nothing, so the report says "Phone calls: not tracked yet" in prose. Britt's framing on the 7/28 call mentioned "emails or voice calls" — this needs a Linear issue for a `call_log` table plus the write in `lib/call.ts` before the report can claim call coverage.
- **Click tracking is off** in `lib/send.ts` (`open_tracking` only). The report reads clicks generically from `email_events`, so the tile fills in automatically the day tracking is enabled — but that is a send-path change (it rewrites every link in outbound client email) and is Zach's call.
- **Event-history scan** — see assumption 1 above.

## Drafted share-with-client message (Britt / Nick)

> **Subject: Campaign reports are live in the tool**
>
> Hi Britt, Nick —
>
> The per-list report we talked about on the 28th is ready. Open any list in the tool and click **Report** in the top right. You'll get a one-page summary of the work done on that list:
>
> - **Research & enrichment** — companies submitted, contacts found, how many we enriched, how many now have verified email and full contact details, and how many companies we flagged as closed or rebranded.
> - **Outreach** — emails sent, how many distinct contacts that reached, and any send failures.
> - **Interactions** — open rate, unique openers, total opens, bounces and unsubscribes.
> - **Who opened** — the actual contact names, companies, email addresses and open timestamps, most recent first. This is the list to hand a rep for follow-up.
>
> Hit **Print / Save as PDF** at the top to produce a clean document you can forward to the AT&T account team. Nothing else is needed from us — Nick, you can generate these yourself any time.
>
> Two things the report deliberately does *not* claim, so you're never quoting a number we didn't measure:
>
> - **Phone calls aren't tracked yet.** The AI voice calls can be placed from the tool, but call outcomes aren't recorded, so the report says so plainly instead of showing a zero. We can add that next if it's a priority.
> - **Link clicks and replies aren't tracked.** Click tracking is off on outbound email today (turning it on rewrites every link in the message, so we wanted your call first), and replies go straight to the sending rep's inbox.
>
> Open rate is measured as *contacts who opened ÷ contacts we emailed*, so a follow-up email to the same person never distorts it. Worth knowing: opens are counted by a tracking pixel, so anyone whose mail client blocks images opens without us seeing it — the real number is a bit higher than reported, never lower.
>
> Happy to walk through it live if that's useful.
