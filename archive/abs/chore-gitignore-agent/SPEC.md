# Spec: ABS / lys-405-opener-routing

- Linear issue: https://linear.app/lysten/issue/LYS-405
- Repo: ~/code/abs/enrichmentPipeline · module: repo root · tier: A
- Routing: clarity=med blast=med failure-cost=med → T2
- Branch: agent/abs-lys-405-opener-routing (based on main @ 869beff, which includes LYS-404 open tracking)

## Task

On the list view, let the user **filter already-sent contacts by open status —
opened vs. sent-but-not-opened** — and act on the filtered set with three
options: (1) send another email, (2) export to CSV for a rep, (3) make an Atlas
call. Reuse the existing gated send path (`apps/web/lib/send.ts`) and Atlas call
path (`apps/web/lib/call.ts`); this issue adds the open-status filter, a CSV
export, and the action wiring. Builds on LYS-404's per-contact open signal
(`email_sends.first_opened_at` / `open_count`, and the filterable "Opened"
stat-card already in the list view).

**"Send another email" must work for BOTH segments.** Non-openers getting a
follow-up nudge is a primary use case (openers are typically handled via CSV /
Atlas call; non-openers get re-emailed). Do NOT restrict the follow-up send to
openers only.

## Definition of done

- [ ] List view can filter already-sent contacts by open status: **Opened** and
      **Not opened** (build on LYS-404's open signal / "Opened" stat-card pattern).
- [ ] **Send another email** works on the current filtered segment — openers AND
      non-openers. A distinct *second* touch (see constraint), records a new
      `email_sends` row, respects the `SENDGRID_LIVE` backstop + the UI "deliver
      for real" confirm.
- [ ] **Export CSV** of the filtered set with rep-useful fields (company, contact
      name, title, email, phone, assigned rep, open count, last-opened). Download
      only — nothing committed to git.
- [ ] **Atlas call** on the filtered set via the existing `callList` path,
      respecting `atlasReady` / `liveAllowedForList` gates.
- [ ] `./gates.sh` passes in the worktree (from repo root).
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, assumptions beyond
      this spec, and a drafted share-with-client message.
- [ ] STOP at the branch. Do not merge, push to main, or deploy.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the
  conservative call and record it in `.agent/SUMMARY.md`.
- Follow AGENTS.md. Minimal diff: touch nothing unrelated to the task.
- Do NOT loosen or bypass `SENDGRID_LIVE` (exact string `"true"`) + the UI confirm,
  or the Atlas live gates, to make a test pass. These are load-bearing.
- ⚠️ **"Send another email" is a SECOND send to already-sent contacts** (openers
  and non-openers both already have `send_status='sent'` from the initial send).
  The existing send path is pending-only (`send_status='pending'`, skips `'sent'`),
  so it CANNOT be reused unchanged. Implement the follow-up as an explicit action
  over the filtered set that inserts a fresh `email_sends` row without relying on
  `send_status='pending'`, and without mutating the initial-send flow. This is the
  main judgment call — record your resolution in SUMMARY.
- Additive only; prefer NO new migration (a second `email_sends` row already models
  a second touch). Do NOT touch the send path's live-gate logic, `middleware.ts`,
  or the SendGrid signature/webhook code from LYS-404.
- Do NOT add dependencies without flagging prominently in the commit message + SUMMARY.
- If gates fail: fix from the failure output, retry ONCE. If still failing, stop and
  write what you tried + the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `apps/web/lib/send.ts` + `apps/web/app/lists/[id]/sendActions.ts` — the gated send
  path to imitate for the follow-up send (env backstop + UI confirm).
- `apps/web/lib/call.ts` + `apps/web/app/lists/[id]/callActions.ts` — Atlas call path
  for action 3.
- `apps/web/app/lists/[id]/ListDetail.tsx` — filter chips + action buttons + the
  "Opened" filter/stat-card added by LYS-404.
- `apps/web/lib/lists.ts` (`getListDetail`, the opens map from LYS-404) — the read to
  filter on.

## Assumptions (made by the spec-writer — review these first)

1. "Not opened" = already-sent with no recorded open (`send_status='sent'` AND
   `open_count=0` / `first_opened_at` null) — a never-sent contact is not a
   "non-opener." The filter scopes to the sent population.
2. Open-status filter → reuse LYS-404's opened signal + the existing filterable
   stat-card/chip pattern; add a complementary "Not opened" segment. No new query
   shape needed.
3. "Send another email" semantics → a second `email_sends` row per targeted contact,
   gated identically to the initial send, for openers and non-openers alike; not a
   `send_status` mutation. Reversible.
4. CSV is a route/client download (not persisted server-side); the repo gitignores
   all PII outputs.
5. No new migration — a follow-up send is just another `email_sends` row.
