# SPEC — Delete a list + Atlas "Make Call" on all lists

**Client:** ABS (Tier A) · **Repo:** ~/code/abs/enrichmentPipeline · **Module:** apps/web
**Branch:** agent/abs-list-delete-atlas-calls
**Requested by:** Zach (direct, 2026-07-24)

## Context

`apps/web` is the ABS enrichment review UI. Two gaps to close:

1. There is no way to delete a list.
2. The Atlas "☎ Make Call" button only appears on the allowlisted demo
   list. It should appear on **every** list, and — per Zach's explicit
   decision — real calls should be placed on **every** list, not just the
   allowlisted one.

Zach's decision on live-dial scope (verbatim): **"Live calls on ALL
lists."** This removes the call-side live-dial safety allowlist. Because
this now dials real prospects from any list, the confirm step in the modal
must be unmissable (see Task 2, step D).

## Task 1 — Delete a list

All child tables cascade on list delete (verified in
`supabase/migrations/*`): `contacts`, `email_sends`, and `enrichment_jobs`
each have `list_id ... references public.lists(id) on delete cascade`. So
deletion is a single delete on `lists`; **no migration is needed.**

**A. Lib** — add to `apps/web/lib/lists.ts`:
```ts
export async function deleteList(id: string): Promise<void> {
  const supabase = createServiceClient();
  const { error } = await supabase.from('lists').delete().eq('id', id);
  if (error) throw new Error(error.message);
}
```

**B. Server action** — add to `apps/web/app/lists/actions.ts`:
```ts
export async function deleteListAction(listId: string): Promise<{ ok: boolean; error?: string }> {
  try {
    await deleteList(listId);
    revalidatePath('/lists');
    return { ok: true };
  } catch (e) {
    return { ok: false, error: e instanceof Error ? e.message : 'Could not delete list.' };
  }
}
```
Import `deleteList` alongside the existing `setListRep` import.

**C. UI** — in `apps/web/app/lists/ListsDirectory.tsx`, add a delete
control to each list card. Requirements:
- A small, unobtrusive trash/"Delete" affordance on the card (e.g. in the
  card header next to the status badge, or in the footer row). Match the
  existing inline-style visual language (no new CSS framework, no new deps).
- Clicking it opens a **confirm modal** (reuse the existing modal styling
  pattern already in this file — see the upload modal). The confirm must
  name the list and warn the action is permanent and removes all its
  contacts. Two buttons: Cancel and a red "Delete list".
- On confirm, call `deleteListAction(list.id)` inside a `useTransition`,
  then `router.refresh()`. Show the action's `error` inline if it fails.
- Do NOT navigate away; the card just disappears on refresh.

Keep the delete purely client-wired through the server action — do not add
an API route.

## Task 2 — Atlas "Make Call" on all lists (live)

**A.** `apps/web/app/lists/[id]/page.tsx` — change the eligibility so the
button shows for any list that has phone contacts and Atlas is configured.
Drop the `isDemoList` requirement:
```ts
const hasPhone = contacts.some((c) => c.phone && toE164(c.phone));
const callEligible = atlasReady().ok && hasPhone;
```
Leave `resettable={isDemoList}` unchanged — the reset flow is separate and
stays allowlisted. Keep the `liveAllowedForList`/`isDemoList` computation if
still referenced by `resettable`; otherwise remove the now-unused local.

**B.** `apps/web/lib/call.ts` — in `callList()`, remove the allowlist from
the live gate so real calls are placed on any list when Atlas is
configured:
```ts
// BEFORE: const live = liveAllowedForList(list) && atlasReady().ok;
const live = atlasReady().ok;
```
Update the function's doc comment and the file header SAFETY note to
reflect that calls are now live for every list when Atlas is configured
(no allowlist). Remove the now-unused `liveAllowedForList` import from
call.ts **only if** it is no longer referenced anywhere in that file.

**C.** `apps/web/lib/call.ts` — in `buildCallPreview()`, set
`liveAllowed: atlasReady().ok` (was `liveAllowedForList(list)`) so the
preview truthfully reflects that the call will be live.

**D. Unmissable confirm** — because ANY list now dials real prospects, the
Make Call modal's final confirm (in `ListDetail.tsx`) must show a clear
live-call warning before the "☎ Call N" button whenever the call will be
live (`callPreview.liveAllowed === true`). Add a red/amber warning banner
in the confirm view, e.g.:
> ⚠ This places **real phone calls** to all {callable} contacts on this
> list via Atlas. This cannot be undone.
Style it with the existing inline-style error/warning pattern already used
in this file. Do not add a second confirm dialog — the banner + the
explicit "☎ Call N" button is the confirm.

**Do NOT touch** `lib/send.ts` or the email-send allowlist — email
send-safety is unchanged. This task changes **calls only**.

## Constraints & guardrails

- No new dependencies. No new API routes. No DB migration.
- TypeScript strict; no `any`. Match surrounding inline-style conventions.
- Do not deploy, push, or merge. Branch only.
- This is Tier-A client work: it stops at branch + preview for Zach's
  review. In your SUMMARY.md, include a drafted one-paragraph
  share-with-client note describing the two new capabilities and the
  live-call behavior change.

## Gates (must be green before you report done)

Run `./gates.sh` at the **repo root** of the worktree
(`~/code/.worktrees/abs/list-delete-atlas-calls`), not in apps/web.
Note (known repo gotcha): gates.sh may not typecheck apps/web on its own —
if so, also run the apps/web typecheck/build directly and report both
results. If gates fail, retry once; if still red, stop and write the
failure into SUMMARY.md.

## Worker protocol

- Retry a failed gate ONCE, then stop.
- Hard stop: never deploy, push to main, or merge.
- Write `.agent/SUMMARY.md` at the worktree root: what changed (by file),
  gate results (paste the tail), any assumptions beyond this spec, and the
  drafted client note.
