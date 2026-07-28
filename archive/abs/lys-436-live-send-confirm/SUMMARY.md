# Summary: LYS-436 — live-send in-modal confirm

## What changed

Single file: `apps/web/app/lists/[id]/ListDetail.tsx`. No server/gating code touched.

1. **Primary send (`runSend` + send modal footer, ~L198 / ~L648-666)**
   - `runSend` now checks `canGoLive`: if the list is live-capable and the user
     hasn't confirmed yet (`liveConfirm === false`), the click only calls
     `setLiveConfirm(true)` and returns — no network call, no send.
   - The actual `runSendAction(listId, canGoLive, …)` call only fires once
     `liveConfirm` is already `true` (i.e. on the second click), and passes
     `canGoLive` as `requestLive` (was hardcoded `true`). For non-live lists
     this is `false` on the first and only click — one-click sandbox/simulate
     behavior is unchanged except the value passed is now truthful.
   - On success, `liveConfirm` is reset to `false` (belt-and-suspenders; `openSend`
     already resets it on every modal open).
   - Modal footer: when `canGoLive && liveConfirm`, an amber warning banner
     appears ("⚠ Deliver REAL email to N recipients, from: <addresses>. This
     cannot be undone.") and the button row swaps to **Back** (returns to the
     normal state, no send) / **Yes, send for real** (fires the send, styled in
     warning amber `#b45309` instead of the normal blue). Otherwise the footer
     is byte-for-byte the original **Cancel** / **Send N** pair.

2. **Follow-up send (`openFollowUp` / `runFollowUp` + follow-up modal footer,
   ~L242-260 / ~L795-815)**
   - Added two new, follow-up-scoped state vars: `followUpCanGoLive` and
     `followUpLiveConfirm`. These are entirely separate from the primary
     `canGoLive`/`liveConfirm` per the spec (only `openSend` sets those; sharing
     would leak stale arm/live state between the two modals).
   - `openFollowUp` resets both to `false` on open, then `followUpCanGoLive` is
     set from `res.liveAvailable` (previously captured but unused) once the
     preview resolves.
   - `runFollowUp` mirrors `runSend`'s two-step gating using the follow-up-scoped
     flags, and passes `followUpCanGoLive` as `requestLive` to
     `runFollowUpSendAction` (was hardcoded `true`).
   - Modal footer mirrors the primary modal's warning-banner / Back /
     "Yes, send for real" swap, scoped to `followUpPreview.targetable` and
     `followUpPreview.fromAddresses`.

## Assumptions beyond the spec

- Warning banner color: reused the app's existing amber palette (`#fffbeb` /
  `#fde68a` / `#92400e`) already used elsewhere in the codebase for
  warning-style call-outs, and gave the confirm button a matching amber
  (`#b45309`) instead of the default blue (`#0091bd`) so it's visually
  distinct at a glance — no new colors invented.
- "Back" button reuses the same neutral outline style as "Cancel" (same
  position, same interaction — it just un-arms instead of closing the modal).
- Requestlive value: rather than introducing a third boolean, `requestLive`
  is passed as `canGoLive` (/ `followUpCanGoLive`) at the point the send
  actually fires, since by construction the guard clause above it guarantees
  `liveConfirm` (/ `followUpLiveConfirm`) is already `true` whenever
  `canGoLive` is `true` at that point — equivalent to `canGoLive && liveConfirm`
  but avoids a redundant condition.
- Did not add a reset of `followUpLiveConfirm`/`liveConfirm` on modal
  backdrop-click-to-close beyond what already existed, since `openSend` /
  `openFollowUp` already reset on every open (the spec's "resets on
  open/reopen" requirement), making an additional reset-on-close redundant.

## Gate results

Worktree had no `node_modules` (fresh worktree, no prior `npm install`). Ran
`npm install` first (no new/changed dependencies — this only materialized the
existing lockfile's packages so `tsc`/`next lint` binaries existed to run).

```
── gate: lint ──
PASS
── gate: typecheck ──
PASS
```

No retry was needed — gates passed on the first run after `npm install`.

## Manual verification

Not run in a browser (no dev server / demo data spun up in this pass) — typecheck
and lint both cover the file; the two-step gating logic was traced by hand against
`sendActions.ts`'s existing signatures (`requestLive` positional arg,
`liveAvailable` field on both preview responses), which were read but not modified.

## Draft share-with-client message

> Live sends now require an explicit two-step confirmation. On any list that's
> allowlisted for real delivery, clicking "Send" (or "Send Another Email" for a
> follow-up) no longer fires immediately — it first shows a clear warning with
> the recipient count and from-address(es), and only sends once you click
> "Yes, send for real." Demo/sandbox lists are unaffected — they still send in
> one click, since nothing real is delivered there. This closes the gap where a
> single click on a live-capable list could send real email with no
> confirmation step.
