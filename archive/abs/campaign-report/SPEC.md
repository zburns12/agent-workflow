# Spec: ABS / campaign-report

- Linear issue: https://linear.app/lysten/issue/LYS-442
- Repo: `~/code/abs/enrichmentPipeline` · module: repo root (web app = `apps/web`) · tier: **A**
- Routing: clarity=med blast=med failure-cost=**high** → **T3** (Opus via Claude Code)
- Branch: `agent/abs-campaign-report`
- Client: AT&T / ABS (Britt, Nick) — committed on the 7/28 call, due Aug 5

## Task

Build the per-list "statement of work" report: a new server-rendered page at
`/lists/[id]/report` that proves to whoever submitted a list that the work got
done. It has a **summary layer** (enrichment rate, emails sent, opens,
interactions, flagged) and, beneath it, a **detail layer** answering "who
specifically opened?" (contact name, company, email, open timestamps). The page
must be handable to a rep or the AT&T account team outside the tool, so it needs
a clean print view — `window.print()` → browser Save-as-PDF is sufficient for
v1. Nick must be able to produce this himself, with no involvement from Zach.

All data already exists: `contacts` (enrichment blob), `email_sends` (+ the
LYS-404 open rollup), `email_events` (full SendGrid event history). **No Supabase
migration is required or permitted for this task.**

## Metric definitions (authoritative — implement exactly these)

The single largest failure mode here is a plausible-but-wrong number on a
client-facing document. Every metric below is defined precisely; do not
substitute your own reading, and do not silently change a denominator.

| Metric | Definition |
|---|---|
| Companies submitted | `count(distinct contacts.company_key)`, falling back to counting contact rows whose `company_key` is null as one company each. Must match the "All companies" stat on the list detail page. |
| Contacts found | `count(contacts)` for the list |
| Enriched | contacts whose `enrichment.status` is `enriched` or `rebranded` |
| Enrichment rate | `Enriched / Contacts found`, rounded like `pct()` in `lib/lists.ts` |
| Verified contact info | contacts with a non-null `email` (same rule as `verifiedPct` in `getListsWithStats`) |
| Fully contactable | contacts with `email` AND `phone` AND `contact_name` (same as `fullyPct`) |
| Emails sent | `count(email_sends where status='sent')` — every delivery, follow-ups included. This is what "how many emails were sent" means to the client. |
| Send failures | `count(email_sends where status='failed')` |
| Contacts emailed | `count(distinct email_sends.contact_id where status='sent')` — report alongside Emails sent so a follow-up campaign can't be mistaken for extra reach |
| Opened (unique) | `count(distinct contact_id)` having ANY `email_sends` row for this list with `open_count > 0` |
| Open rate | `Opened (unique) / Contacts emailed` — **never** over Emails sent, and never over Contacts found |
| Total opens | `sum(email_sends.open_count)` for the list |
| Clicks / Bounces / Unsubscribes | from `email_events`, grouped by `event_type`, joined to this list's sends (see join rule below) |
| Flagged | contacts whose `enrichment.status` is `closed` or `rebranded` — the **existing** definition from `lib/lists.ts`; label it "Flagged (closed or rebranded)" so it can't be misread as "interested" |

**`email_events` → `email_sends` join rule.** `email_events.sg_message_id`
carries a suffix; `email_sends.sendgrid_message_id` holds the base id. Join on
`split_part(email_events.sg_message_id, '.', 1) = email_sends.sendgrid_message_id`.
This is the exact bug LYS-438 fixed — see
`supabase/migrations/20260723010000_fix_open_rollup_base_match.sql`. Getting
this wrong yields a silently empty detail table.

**Honest zeros.** Where a metric has no data source yet (calls, clicks,
replies — see Assumptions 1–3), render an explicit "not tracked" note instead
of a bare `0`. A `0` on a client-facing report asserts "we measured this and it
didn't happen"; that would be a false statement about our own work.

## Definition of done

- [ ] `/lists/[id]/report` renders for any list. A list with no sends yet shows
      the enrichment section plus an explicit "no emails sent yet" state — not
      a 404 and not a page of zeros.
- [ ] Summary layer shows every metric in the table above, using those exact
      definitions, with each denominator visible in the label or subtext (e.g.
      "38 of 120 emailed contacts opened").
- [ ] Detail layer lists every contact with a recorded open: contact name,
      company, email, first open, last open, open count. Sorted most-recent
      open first.
- [ ] Print view: `@media print` CSS gives a clean, paginated document — nav,
      buttons and filters hidden, list name + generated-on date in the header,
      table headers repeating across pages. A "Print / Save as PDF" button
      calls `window.print()`.
- [ ] All aggregation lives in ONE exported pure function (no I/O, no Supabase
      client) in `apps/web/lib/campaignReport.ts`, taking already-fetched rows
      and returning the summary + detail view models. This is the part Zach
      reviews line-by-line against the table above — keep it readable and
      comment each denominator.
- [ ] `apps/web/app/lists/[id]/ListDetail.tsx` gains exactly ONE change: a link
      to the report. Do not refactor that file.
- [ ] NO new dependencies. NO Supabase migration. NO change to `lib/send.ts`,
      `lib/call.ts`, `middleware.ts`, or any SendGrid live-send gating.
- [ ] `./gates.sh` passes in the worktree (run from repo root)
- [ ] Verified by actually rendering it, not by reasoning about it. Start local
      Supabase, seed a scenario with throwaway SQL via `psql`, start the dev
      server in the BACKGROUND (`npm run web &` — never in the foreground, it
      does not exit), then `curl -si http://localhost:3000/lists/<id>/report`.
      Assert: HTTP 200, and the rendered HTML contains the computed numbers you
      expect for the seeded data. Paste the relevant HTML excerpt and the seed
      SQL into `.agent/SUMMARY.md`.
- [ ] The seeded scenario MUST exercise all four of these, and the summary must
      state the expected vs actual number for each:
      (a) partial enrichment — some contacts `enriched`, some `nomatch`, one
          `closed` and one `rebranded`;
      (b) two `email_sends` rows for the SAME contact (a follow-up), to prove
          Emails sent ≠ Contacts emailed and that open rate uses the right
          denominator;
      (c) one contact opened, one sent-but-not-opened;
      (d) an `email_events` row whose `sg_message_id` carries the `.recvd-...`
          suffix, to prove the base-id join works — if the detail table comes
          back empty, this join is why.
      Do NOT commit the seed SQL as a migration or a seed file.
- [ ] Print view verified structurally, not visually: confirm the `@media print`
      rules exist and are scoped correctly, and note in the summary that visual
      print confirmation is the reviewer's step (a headless worker cannot render
      a print preview — do not claim you did).
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, the seed SQL, the
      expected-vs-actual numbers for (a)–(d) above, assumptions encountered
      beyond this spec, **and the drafted share-with-client message for
      Britt/Nick**
- [ ] Work is COMMITTED on the branch (`git add` + `git commit`). A summary
      written over an uncommitted tree is not a finished task.
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.
      (The issue's "ready in production by EOD Wed" is Zach's merge + deploy,
      not yours.) You are push-denied by design; the orchestrator pushes.
- [ ] Final step: `~/code/agent-workflow/phase2-kit/bin/announce-done.sh abs/campaign-report finished`
      (or `... gates-failed` if you stopped on a red gate after your one retry).

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the
  conservative judgment call and record it in `.agent/SUMMARY.md`.
- Follow AGENTS.md. Minimal diff: touch nothing unrelated to the task.
- Do NOT let real email send outside sandbox mode; do not touch the
  `SENDGRID_LIVE` gate for any reason, including "to make a test pass".
- Do NOT import `createServiceClient()` into a Client Component. The report page
  is a Server Component; fetch there, pass view models down.
- Do NOT commit anything under `**/data/`, `**/intake/`, `**/output/`, or
  `**/ui/mockup.html` — real client PII. Screenshots under `.agent/` must use
  seeded fake data, never real contacts.
- Do NOT add a public/unauthenticated share link for the report. It stays behind
  the existing passcode gate; a new auth surface is out of scope.
- Styling: match the repo's existing inline-style convention (see
  `ListDetail.tsx`). No CSS framework, no styled-components.
- If gates fail: fix using the failure output, retry ONCE. If still failing,
  stop and write what you tried and the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `apps/web/app/lists/[id]/page.tsx` — Server Component that fetches via
  `lib/`, maps rows to a view model, `export const dynamic = 'force-dynamic'`.
  Imitate this structure for the report page.
- `apps/web/app/lists/[id]/ListDetail.tsx:405-409` — the `StatCard` strip.
  Reuse this visual language for the summary tiles (extract/copy the component;
  do not rewrite ListDetail).
- `apps/web/lib/lists.ts` — `getListsWithStats()` / `getListDetail()`: the
  data-access pattern, and the source of truth for `pct()`, `verified`, `fully`
  and `flagged`. Your numbers must agree with this file's.
- `apps/web/lib/emailEvents.ts` — how `email_events` rows are shaped and the
  `sg_message_id` suffix reality.
- `supabase/migrations/20260723010000_fix_open_rollup_base_match.sql` — the
  base-id join rule, in SQL.
- `apps/web/app/templates/page.tsx` + `TemplateLibrary.tsx` — the most recent
  page/component pair in the repo; follow its file organization.

## Assumptions (made by the spec-writer — review these first)

1. **Atlas calls are excluded from v1.** `callList()` in `apps/web/lib/call.ts`
   returns `{placed, failed, skipped}` in memory and persists nothing — there is
   no call-log table anywhere in `supabase/migrations/`. Chose to render "Calls:
   not tracked yet" rather than invent a table, because a migration plus a
   change to the call path forces full review and is not in the issue's
   acceptance criteria (which lists only enrichment, sends, opens,
   interactions). **This is the one committed scope item that does not ship —
   Britt's framing mentioned "emails or voice calls".** Needs a follow-up issue.
2. **Clicks will read as "not tracked".** `lib/send.ts:271` sets
   `tracking_settings: { open_tracking: { enable: true } }` only — click
   tracking is off, so no `click` events exist to report. Chose to read clicks
   generically from `email_events.event_type` (so they appear automatically the
   day tracking is enabled) and label them "not enabled" until then. Did NOT
   turn click tracking on: it rewrites every link in outbound client email, which
   is a send-path change and Zach's call, not a worker's.
3. **Replies are out.** SendGrid's Event Webhook has no reply event; nothing in
   the repo ingests inbound mail. Chose to define "interactions" as opens +
   clicks + unsubscribes, and to omit replies rather than show an empty
   "Replies" tile that reads as "nobody replied".
4. **"Flagged/interested" resolved to the existing "flagged".** The capture
   conflates a data-quality flag with buying interest. The issue's own
   data-sources line points at "flagged status (existing per-list view)", so
   chose `enrichment.status in (closed, rebranded)` — consistent with the Lists
   page — and labeled it explicitly so it can't be read as "interested". There
   is no interest signal in the schema.
5. **Open rate denominator = contacts emailed**, not emails sent and not
   companies submitted. Follow-up sends to the same contact would otherwise
   deflate the rate. Chose the denominator that makes the report defensible to
   a client, and required it to be visible in the label.
6. **Print, not generated PDF.** The issue allows either; chose `@media print` +
   `window.print()` because a real PDF library is a new dependency (AGENTS.md
   forces full review on those) for no v1 gain.
7. **New route rather than a tab inside ListDetail.** `ListDetail.tsx` is 888
   lines of client component with send/call/generate state; adding a report mode
   inside it risks the send flow. A separate Server Component route keeps blast
   radius at "one new page + one new link".
8. **Report covers a list, not a "campaign".** The capture uses
   "list/campaign" interchangeably; the schema's unit is `lists`, and the client
   submits lists. Chose per-list, titled with the list name.
9. **No date-range or rep filtering.** Those belong to the leadership/aggregate
   reporting the issue explicitly assigns to LYS-435. v1 is one list, all time.

## One housekeeping item

`.claude/settings.json` in this worktree was generated by the orchestrator
(this repo had no worker permission envelope). It is untracked. Commit it as a
SEPARATE commit — `chore(repo): worker permission envelope for agent dispatch`
— so it stays reviewable apart from the feature diff. Do not edit it; if a
command you legitimately need is missing, say so in `.agent/SUMMARY.md` and let
the permission prompt ring rather than widening the envelope yourself.
