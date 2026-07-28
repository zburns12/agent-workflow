# Spec: ABS / lys-436-live-send-confirm

- Linear issue: https://linear.app/lysten/issue/LYS-436
- Repo: ~/code/abs/enrichmentPipeline · module: apps/web · tier: A
- Routing: clarity=high blast=low failure-cost=med → T2
- Branch: agent/abs-lys-436-live-send-confirm

## Task

Add an explicit, two-step in-modal confirmation before a **live** email send
fires, for both the primary send ("Send N") and the LYS-405 follow-up ("Send
Another Email"). The entire change lives in the client component
`apps/web/app/lists/[id]/ListDetail.tsx`. Today both send buttons call their
server action with `requestLive=true` hardcoded, with no per-click confirm —
the `liveConfirm`/`canGoLive` state that looks like the safety gate is
vestigial (declared and reset, but never read). Wire it: when a list is
actually live-capable, the first click on the send button swaps it into a
distinct "⚠ Deliver REAL email to N contacts" state showing the recipient
count and from-address(es); only the second, explicit click fires the send
with `requestLive=true`. When the list is NOT live-capable (sandbox/simulate),
the button behaves exactly as it does now but calls with `requestLive=false` —
no extra step, no visual change. The server-side gate (`SENDGRID_LIVE` env +
`liveAllowedForList` allowlist) is already correct and MUST NOT be touched;
this task only makes the client stop firing live blasts on a single
unconfirmed click.

## Definition of done

- [ ] Primary send: on a live-capable list (`canGoLive === true`), the first
      click on "Send N" enters a confirm state (inline, within the send modal)
      that displays the recipient count and the from-address(es); a second
      explicit click ("Yes, send for real") calls `runSendAction(listId, true, …)`.
      A "Cancel"/"Back" affordance returns to the normal state without sending.
- [ ] Primary send on a non-live list (`canGoLive === false`): one click sends
      immediately, calling `runSendAction(listId, false, …)`. No confirm step.
- [ ] Follow-up send: same two-step behavior, using its OWN live-capability and
      confirm state (do not reuse the single primary `canGoLive`/`liveConfirm` —
      only `openSend` sets those, so sharing them leaks stale state into the
      follow-up modal). Capture `res.liveAvailable` in `openFollowUp` into a
      follow-up-scoped flag; gate `runFollowUpSendAction(listId, ids, <confirmed>, …)`.
- [ ] Follow-up on a non-live list: one click sends with `requestLive=false`.
- [ ] The confirm state is visually distinct from the normal send button
      (e.g. warning color) so a mis-targeted blast is obvious before it fires.
- [ ] Confirm state resets when the modal closes/reopens and after a completed
      send (no sticky "armed" state on next open).
- [ ] `./gates.sh` passes in the worktree (run from repo root).
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, any assumptions
      beyond this spec, and a drafted share-with-client message (Tier A).
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy, do
      not trigger any send.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the
  conservative judgment call and record it in `.agent/SUMMARY.md`.
- Follow AGENTS.md. Minimal diff: this is a ONE-FILE change to
  `apps/web/app/lists/[id]/ListDetail.tsx`. Do not modify `lib/send.ts`,
  `sendActions.ts`, or any server/gating code.
- Do NOT loosen, bypass, or "simplify" the server-side live-send gate
  (`SENDGRID_LIVE` + `liveAllowedForList`). AGENTS.md treats this gate as
  load-bearing. This task makes the CLIENT honor it via an explicit confirm;
  it does not change what the server allows. The documented invariant is that
  live delivery requires the "Deliver for real" confirm — you are implementing
  the confirm that was missing, not changing the gate.
- Do NOT change the sandbox/simulate path behavior beyond passing
  `requestLive=false` (it already downgrades server-side; passing false is the
  truthful value and must not alter the current one-click UX).
- Do NOT add dependencies. Match the existing inline-style / `useState` /
  `startTransition` idiom already in the file.
- Do NOT touch files under `**/data/`, `**/intake/`, `**/output/`, or commit PII.
- If gates fail: fix from the failure output, retry ONCE. If still failing,
  stop and write what you tried + the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `apps/web/app/lists/[id]/ListDetail.tsx` — the file to change.
  - `openSend` (~L181) already does `setCanGoLive(res.liveAvailable)` — the
    flag you must now read. `liveConfirm` (L104) is the vestigial confirm flag.
  - `runSend` (~L198) currently hardcodes `runSendAction(listId, true, …)` —
    this is the primary call site to gate.
  - Send modal footer buttons (~L649-652) — where the primary Cancel/Send
    buttons render; the confirm state swaps in here.
  - `openFollowUp` (~L242) / `runFollowUp` (~L252) — follow-up flow; add its
    own `liveAvailable` capture + confirm state. Modal footer ~L795-798.
- `apps/web/app/lists/[id]/sendActions.ts` — READ ONLY, for signatures:
  `previewSendAction`/`previewFollowUpSendAction` both already return
  `liveAvailable`; `runSendAction`/`runFollowUpSendAction` take `requestLive`.

## Assumptions (made by the spec-writer — review these first)

1. Confirm UX = inline two-step within the existing modal (not a checkbox or
   native `confirm()`) → chosen per Zach's explicit selection this session;
   least misclick-prone and on-brand with the existing modal styling.
2. Follow-up gets its OWN confirm/live-capability state rather than sharing the
   primary's → chosen because only `openSend` sets `canGoLive`; sharing would
   leak stale state into the follow-up modal (a latent bug). Smallest correct
   interpretation.
3. Non-live sends now pass `requestLive=false` (was hardcoded `true`) → chosen
   because the server already downgrades non-allowlisted lists to sandbox, so
   this is behavior-preserving and makes the client's intent truthful. Not a
   gate change.
4. "Show from-address(es)" in the confirm reuses `preview.fromAddresses` /
   `followUpPreview.fromAddresses` already present in the modal → no new server
   data needed.
5. Confirm state is component-local `useState`, reset on modal open and after a
   completed send → matches the file's existing reset pattern in `openSend`.
