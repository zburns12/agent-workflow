# Summary: LYS-405 — opener/non-opener filter + actions

## What changed

**Data layer**
- `apps/web/lib/lists.ts` — `getListDetail` now also fetches `reps` and returns
  them, so the list page can resolve each contact's rep name (needed for the
  CSV "Assigned Rep" column).
- `apps/web/app/lists/[id]/page.tsx` — resolves each row's effective rep via
  `resolveRepId` and attaches `repName` to `ContactView`.

**Follow-up send (the "second touch")** — `apps/web/lib/send.ts`
- Added `buildFollowUpPreview(listId, contactIds)` and
  `sendFollowUp(listId, contactIds, requestLive, templateId, customEmail)`.
- `sendFollowUp` targets an **explicit contact-id set** (not
  `send_status='pending'`), inserts a fresh `email_sends` row per recipient,
  and does **not** touch `contacts.send_status` or `lists.status`. Same
  simulate/sandbox/live gating as `sendList` (`resolveSendMode` +
  `liveAllowedForList`) — untouched gate logic, just reused.
- `apps/web/app/lists/[id]/sendActions.ts` — added
  `previewFollowUpSendAction` / `runFollowUpSendAction` server actions
  wrapping the above, following the exact `{ ok, error }` /
  `revalidatePath` convention of the existing `runSendAction`.

**Scoped Atlas call** — `apps/web/lib/call.ts` / `callActions.ts`
- `buildCallPreview` and `callList` both gained an optional `contactIds`
  parameter that narrows the query to that set (via `.in('id', ...)`) instead
  of the whole list. No change to the live/simulate gate
  (`liveAllowedForList` + `atlasReady`) — purely scopes *which* contacts are
  candidates.
- Header "Make Call" button is unchanged behavior (calls with no id filter =
  whole list); the new segment toolbar passes the filtered ids.

**UI** — `apps/web/app/lists/[id]/ListDetail.tsx`
- Added a **"Not opened"** stat card alongside the existing "Opened" one
  (LYS-404). Both now explicitly require `sendStatus === 'sent'` in their
  filter predicate (previously "Opened" only checked `openCount > 0`, which
  was equivalent in practice but not explicit).
- When either "Opened" or "Not opened" is the active filter, a **segment
  action bar** appears above the table showing the filtered count and three
  buttons: **Send Another Email**, **Export CSV**, **Atlas Call** (last one
  gated by the same `callEligible` prop as the header button).
- **Send Another Email** opens a dedicated modal (separate state from the
  primary Send List modal — deliberately not reused, to avoid any risk of
  entangling the primary send flow) that previews/sends the follow-up to the
  current filtered segment.
- **Export CSV** is a pure client-side `Blob` download (company, contact
  name, title, email, phone, assigned rep, open count, last opened) —
  nothing persisted server-side or written to disk.
- **Atlas Call** reuses the existing call modal, scoped via the new
  `contactIds` param.

## Gate results

`./gates.sh` from repo root: **lint PASS, typecheck PASS** (no retry needed).

## Verification performed

No test runner exists in this repo (per AGENTS.md). Since this is a UI-facing
change, I did not stop at gates — I started the dev server, wired
`apps/web/.env` to the already-running local Supabase instance, seeded a
`Demo — Send Test` list with one opener contact (`open_count=3`) and one
non-opener (`open_count=0`, both `send_status='sent'`), and:

1. Confirmed via the rendered list page that the new "Not opened" stat card
   and the rep name (`repName` wiring) render correctly server-side.
2. Exercised `buildFollowUpPreview`/`sendFollowUp` and the scoped
   `buildCallPreview`/`callList` directly inside the real Next.js server
   runtime (via a temporary route handler, removed before finishing):
   - Follow-up send targeted **both** the opener and non-opener contact in
     one call (confirms the "must work for BOTH segments" requirement).
   - `contacts.send_status` was verified unchanged (`sent` → `sent`)
     before/after the follow-up send.
   - A **second, distinct** `email_sends` row was inserted per contact
     (verified via direct REST query) — the original opener's row with
     `open_count=3` was left untouched; the new rows start at `open_count=0`
     as fresh sends.
   - Scoped Atlas call with `contactIds=[nonOpenerId]` only targeted that one
     contact, not the opener — confirms filtering works.
   - Both ran in `simulate` mode (no `SENDGRID_API_KEY`/`ATLAS_API_KEY` set
     in the local test env) — no real send/call was attempted.
3. Deleted the temporary route, the local `.env`, and reset `.next` build
   cache before the final gate run. `git status` confirms the working tree
   only contains the 7 intended file changes.

I did not have a way to drive real browser click/type interactions in this
environment (no interactive browser tool available), so the modal open/close
and button-click wiring were verified by code review + the server-side proof
above rather than a literal click-through. The JSX follows the exact
structural pattern of the existing Send/Call modals (same state machine
shape: open → preview → confirm → result), which are already
battle-tested in this codebase.

## Assumptions (beyond the spec-writer's, which I accepted as-is)

1. **No explicit "deliver for real" checkbox exists in the current UI** —
   the primary `runSend` already calls `runSendAction(listId, true, ...)`
   unconditionally with a code comment "Demo: send for real, no confirm
   checkbox... Server still gates live delivery." I mirrored this exact
   pattern for the follow-up send (`runFollowUpSendAction(listId, ids, true,
   ...)`) rather than inventing a new checkbox UI, since the actual
   load-bearing gate is server-side (`SENDGRID_LIVE` + `liveAllowedForList`)
   regardless of what the client "requests."
2. **Segment action bar visibility** — the three actions (send/export/call)
   only appear while an open-status filter chip ("Opened" or "Not opened")
   is active, rather than always-visible buttons that operate on whatever
   `search`/`statusFilter` happen to be set. This matches the spec's framing
   ("filter... and act on the filtered set") without introducing ambiguity
   about what "the filtered set" means when no open-status filter is chosen.
3. **CSV export scope** — exports exactly the rows currently `shown` (i.e.
   respects the open-status filter *and* any active search text), narrowed
   defensively to `sendStatus === 'sent'` rows only, consistent with "export
   of the filtered set" applying to the already-sent population this feature
   is about.
4. **Follow-up send/Atlas-call targeting** — both snapshot the filtered
   contact ids at the moment the action button is clicked (via `shown`
   at click time), not a live-recomputed filter, so switching filters while
   a modal is open can't retarget an in-flight action.
5. Kept `buildCallPreview`/`callList`'s new `contactIds` param **optional**
   and additive — omitting it preserves the exact existing "whole list"
   behavior used by the header "Make Call" button, so that path is
   byte-for-byte unchanged in behavior.
6. No new dependencies were added.

## Drafted client-facing message

> Shipped: you can now filter a list's already-sent contacts into **Opened**
> and **Not opened** segments (building on the open-tracking we added last
> round). Once you pick a segment, three actions appear right there:
>
> - **Send Another Email** — a follow-up touch to just that segment. Works
>   for openers (e.g. "you're engaged, here's more") and non-openers (e.g. "a
>   reminder in case you missed it") alike. It's a genuinely new email send —
>   it doesn't overwrite or resend the original, it logs a second, separate
>   send so your history stays accurate.
> - **Export CSV** — a rep-ready spreadsheet (company, contact, title, email,
>   phone, assigned rep, open count, last opened) for that same segment,
>   downloaded straight to your machine.
> - **Atlas Call** — place AI voice calls to just that segment, same safety
>   gates as before (only live for the sandboxed demo list; everything else
>   simulates).
>
> All the existing safety rails are untouched — live email/call still
> requires the same environment flags we've had in place, so nothing here
> changes what's safe to click during a demo.
