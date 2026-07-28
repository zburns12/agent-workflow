# Spec: ABS / lys-404-open-tracking-ingest

- Linear issue: https://linear.app/lysten/issue/LYS-404
- Repo: ~/code/abs/enrichmentPipeline · module: repo root · tier: A
- Routing: clarity=high blast=med failure-cost=med → T2
- Branch: agent/abs-lys-404-open-tracking-ingest

## Task

Ingest the SendGrid **Event Webhook** so email opens (and clicks/bounces/unsub)
are captured, tied back to the contact/company that opened them, and surfaced
per-contact in the list view. Sends already record to `email_sends` with a
`sendgrid_message_id` (see `apps/web/lib/send.ts`); this issue adds the **inbound**
side only: a webhook route that receives SendGrid events, persists them
idempotently, joins them to `email_sends` via `sendgrid_message_id`, and exposes
an "opened" signal per contact in the UI. This is the tracking backbone that the
follow-up workflow (LYS-418) branches on. **No changes to the send path.**

## Definition of done

- [ ] Route handler (e.g. `POST /api/sendgrid/events`) that accepts SendGrid
      Event Webhook batches, is **authenticated** (SendGrid Signed Event Webhook
      verification if a verification key is configured; otherwise a shared-secret
      query param matching the existing `api/send-test` / `api/unlock` convention),
      and returns 2xx quickly.
- [ ] Additive migration: an `email_events` table (event type, `sg_message_id`,
      `sg_event_id` **UNIQUE** for idempotency, email, event timestamp, raw jsonb)
      **plus** a denormalized rollup on `email_sends` (`first_opened_at`,
      `open_count`) for cheap list-view reads.
- [ ] Idempotent on SendGrid's `sg_event_id` — redelivered/duplicate events never
      double-count.
- [ ] Events join to the contact via `email_sends.sendgrid_message_id → contact_id`.
      Events with no matching send are logged and dropped, never errored.
- [ ] List view surfaces per-contact open state (opened / not opened, plus open
      count + last-open time), read-only, via `createServerClient` per the
      `lib/lists.ts` pattern.
- [ ] `./gates.sh` passes in the worktree (run from repo root).
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, assumptions
      encountered beyond this spec, and a drafted share-with-client message.
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the
  conservative call and record it in `.agent/SUMMARY.md`.
- Follow AGENTS.md. Minimal diff: touch nothing unrelated to the task.
- Migration is **additive only** — no destructive change to existing `email_sends`
  columns; do NOT expand the `lists.status` enum.
- Do NOT touch the send path or the `SENDGRID_LIVE` live-send gate.
- Webhook DB writes use the **service-role** client (server-only, no user session).
  Never import `createServiceClient` into a Client Component or expose it to the
  browser.
- SendGrid retries and duplicates events — ingestion MUST be idempotent.
- Do NOT accept unauthenticated POSTs that write to the DB.
- Do NOT add new dependencies without flagging prominently in the commit message
  and SUMMARY.
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop
  and write what you tried and the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `apps/web/app/api/send-test/route.ts`, `apps/web/app/api/unlock/route.ts` —
  route handler + secret-gating pattern.
- `apps/web/app/api/lists/upload/route.ts` — service-role write from a route handler.
- `apps/web/lib/lists.ts` / `apps/web/lib/reps.ts` — data-access + list-view read pattern.
- `supabase/migrations/20260722000000_enrichment_jobs.sql` — additive migration +
  index + RLS style to imitate.
- `apps/web/lib/send.ts` (the `email_sends` insert carrying `sendgrid_message_id`)
  — the join key source.

## Assumptions (made by the spec-writer — review these first)

1. Storage shape ambiguous → chose a separate `email_events` table + rollup
   columns on `email_sends`, because it preserves full event history
   (clicks/bounces/unsub that LYS-418 will need) while keeping list-view reads
   cheap. Reversible.
2. Webhook auth method unspecified → Signed Event Webhook verification if a key is
   present, else a shared-secret query param matching existing routes, because it
   follows repo convention and avoids an unauthenticated DB-writing endpoint.
3. "tie back to company and contact" → join via `email_sends.sendgrid_message_id`
   (already indexed), the documented tracking backbone in the schema comment.
4. Scope limited to opens for the UI filter; clicks/bounces/unsub are persisted but
   not surfaced beyond opens (action lives in later tickets per the issue).
