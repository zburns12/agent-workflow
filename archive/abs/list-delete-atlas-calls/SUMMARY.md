# SUMMARY — Delete a list + Atlas "Make Call" on all lists (live)

Branch: `agent/abs-list-delete-atlas-calls` · Module: `apps/web`
Status: implemented, gates green, **branch only — not pushed/deployed/merged**.

## What changed (by file)

### Task 1 — Delete a list
- **`apps/web/lib/lists.ts`** — added `deleteList(id)`: a single service-role
  `delete` on `lists`. Child tables (`contacts`, `email_sends`,
  `enrichment_jobs`) cascade on `on delete cascade`, so no migration is needed.
- **`apps/web/app/lists/actions.ts`** — added `deleteListAction(listId)` server
  action: calls `deleteList`, `revalidatePath('/lists')`, returns
  `{ ok, error? }`. Imported `deleteList` alongside the existing `setListRep`.
- **`apps/web/app/lists/ListsDirectory.tsx`** —
  - Imported `deleteListAction`.
  - Added a small 🗑 trash affordance in each card header, next to the status
    badge (wrapped badge + button in a right-aligned flex group). Inline-style,
    no new CSS/deps.
  - Added delete state (`deleteTarget`, `deleteError`, `deletePending` via a
    dedicated `useTransition`) and a `confirmDelete()` handler that calls the
    action inside the transition, then `router.refresh()` on success; the
    action's `error` renders inline on failure.
  - Added a confirm modal (reusing the existing upload-modal styling pattern)
    that names the list, warns the action is permanent and removes all its
    companies/contacts, with **Cancel** and a red **Delete list** button. No
    navigation on success — the card just disappears on refresh. No API route.

### Task 2 — Atlas "Make Call" on all lists (live)
- **`apps/web/app/lists/[id]/page.tsx`** — `callEligible` now
  `atlasReady().ok && hasPhone` (dropped the `isDemoList` requirement). Kept the
  `isDemoList = liveAllowedForList(list)` local because `resettable={isDemoList}`
  still uses it (reset flow stays allowlisted). Updated the comment.
- **`apps/web/lib/call.ts`** —
  - `callList()` live gate is now `const live = atlasReady().ok;` (removed the
    `liveAllowedForList(list)` allowlist). Real calls now go out on any list when
    Atlas is configured.
  - `buildCallPreview()` now sets `liveAllowed: atlasReady().ok` so the preview
    truthfully reflects that the call will be live.
  - Removed the now-unused `liveAllowedForList` import (no remaining references
    in this file).
  - Rewrote the file-header SAFETY note, the `callList` doc comment, and the
    inline "simulate" comment to reflect no allowlist on the call side.
- **`apps/web/app/lists/[id]/ListDetail.tsx`** — added an unmissable red warning
  banner in the Make Call modal's confirm view, shown whenever
  `callPreview.liveAllowed === true`, immediately above the "☎ Call N" button:
  "⚠ This places **real phone calls** to all N contacts on this list via Atlas.
  This cannot be undone." Styled with the existing inline error/warning pattern.
  No second confirm dialog — banner + explicit "☎ Call N" button is the confirm.

**Untouched (per spec):** `lib/send.ts` and the email-send allowlist — email
send-safety is unchanged. No DB migration, no new API routes, no new deps.

## Gate results

`./gates.sh` at the worktree repo root. Dependencies were not installed in this
fresh worktree, so `npm install` was run first (added 373 packages), then:

```
── gate: lint ──
PASS
── gate: typecheck ──
PASS

── gates summary ──
lint: pass
typecheck: pass
```

The typecheck gate runs `tsc --noEmit` against **both** `apps/web/tsconfig.json`
and `packages/enrichment/tsconfig.json`, so the known "gates.sh may not
typecheck apps/web" gotcha does not apply here — apps/web is typechecked
explicitly and passes. (No test gate is configured in this repo.)

## Assumptions beyond the spec

- **Trash affordance placement/icon:** put a 🗑 button in the card header next
  to the status badge (spec offered header-or-footer); used an emoji glyph to
  match the file's existing emoji-in-inline-style language (e.g. the upload ↥).
- **Dedicated delete transition:** the file's existing `useTransition` discards
  its pending flag (`const [, startTransition]`); I added a separate
  `deletePending` transition so the modal's Delete button can show a
  "Deleting…" / disabled state.
- **Confirm copy** names the list and cites the company count
  (`deleteTarget.companies`) as a concrete "removes all its contacts" warning.
- Ran `npm install` because the worktree had no `node_modules`; this only
  populates dependencies and does not change any committed file.

## Drafted client note (share with client)

> Two updates are ready for review on the lists dashboard. First, you can now
> **delete a list**: each list card has a small trash control that opens a
> confirmation naming the list before anything is removed — deleting a list
> permanently removes it along with all of its companies, contacts, send
> history, and enrichment data, so it's guarded behind that confirm. Second, the
> **Atlas "Make Call"** feature is now available on **every** list (previously
> only the demo list), and calls are placed for real to all contacts with a
> phone number when Atlas is configured. Because any list can now dial real
> prospects, the call dialog shows a clear red warning before you place the
> calls, spelling out how many real calls will go out and that the action can't
> be undone. Email sending behavior is unchanged.
