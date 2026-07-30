# Follow-up spec: LYS-433 pass 3 — two items

- Linear issue: https://linear.app/lysten/issue/LYS-433
- Repo: `~/code/abs/enrichmentPipeline` · this worktree · tier: **A**
- Branch: `agent/abs-template-library`, currently at `0fa62bb` (pass 2) on top of `e9c8652`
  (pass 1). **Commit this as ONE further commit on top of `0fa62bb`.** Do not amend,
  rebase or squash either earlier commit.
- Read `.agent/SPEC.md`, `.agent/FIXES.md`, and `.agent/SUMMARY.md` first. Passes 1 and 2
  are both verified good — gates green, seeded copy byte-identical, migration re-runnable
  (I reproduced the double-apply myself), live-send gate untouched. **Do not redesign
  anything.** Two changes only.

## Item 1 — a brace in the operator-typed Partner name burns the whole list (the real fix)

Pass 2 added `assertSendableCopy(template)`, which validates the *template* copy before
any HTTP. But the per-send **partner name**, typed by the operator on the pre-send screen,
is never validated. Reproduced:

```
template (valid, passes save-validation):  "Hello {{first_name}}, your rep {{partner_name}}."
partner name:                              "Sales {{East}}"
renders to:                                "Hello Dana, your rep Sales {{East}}."
post-render assertion at send.ts:331:      throws — for EVERY recipient
```

Because that assertion sits *inside* the per-recipient `try`, it fires after each contact
has already flipped `pending` → `failed`, and the list ends up `complete`. The operator
corrects the typo, retries, and **zero** contacts send — there are no `pending` rows left.
Recovery needs a manual DB reset. Pass 1 could not fail this way; pass 2 introduced it.

**Required behaviour:**

- Validate the resolved partner-name value **up front, in the same place
  `assertSendableCopy` already runs** — before the list lookup, before any contact or list
  status write, before the recipient loop, before any HTTP. Apply to `sendList` and
  `sendFollowUp` (and `sendTestEmail` if it takes a partner value).
- On rejection: throw with a message naming the field and the problem, so it surfaces
  through the existing `ActionResult` error path on the pre-send screen. **Contacts must
  stay `pending` and the list status must be unchanged** — the send simply does not start.
- Keep the post-render assertion exactly where it is, as a backstop that should now never
  fire for a send-wide value.

**Scope boundary — read this carefully.** Validate **send-wide operator inputs** (the
partner name) up front. Do NOT start pre-validating **per-recipient data** — contact
names, company names from enriched data. If one company record contains `{{something}}`,
failing that single recipient through the existing post-render path is the CORRECT
behaviour and must keep working: one bad row must not block the other 99. The distinction
is the whole point: send-wide values fail the send before it starts, per-recipient values
fail only their own recipient.

**Verify, don't assume.** In simulate mode (`SENDGRID_API_KEY` unset — assert
`resolveSendMode` returns `simulate` first), demonstrate all of:
1. Bad partner name → send throws, **zero** `email_sends` rows written, every contact
   still `pending`, list status unchanged, and a corrected retry then sends normally.
2. A company/contact name containing `{{oops}}` with clean copy and a clean partner name
   → only that recipient fails (recorded the existing way), others send fine.
3. A normal send still works end to end and still records `template_id`.

## Item 2 — close the migration's drop/create window

`supabase/migrations/20260728000000_email_templates.sql:44` and `:55` use
`drop … if exists` immediately followed by `create`. That is safely re-runnable (verified),
but not interruption-safe: a hand-run that dies between the drop and the create leaves
production with no `updated_at` trigger, or — worse — **no RLS policy** on
`email_templates`. These migrations are applied BY HAND with no CI, so that window is
worth removing.

**Required behaviour:** make the trigger and the policy be created **only when absent**,
via catalog-guarded `DO` blocks (check `pg_trigger` / `pg_policies`), so no run ever
removes an existing object. Still additive-only, still re-runnable.

Rationale for "create only when absent" over drop/create-in-a-transaction: a future change
to the trigger or policy definition should arrive as a NEW migration file, not by
re-running this one. Note that tradeoff in the file's comment so the next person isn't
surprised that editing this file's policy body won't take effect on a re-run. Do not add
`begin`/`commit` — the Supabase CLI and the dashboard SQL editor each already wrap
execution, and a nested explicit transaction is more likely to confuse than help.

**Verify:** `supabase db reset` from scratch, then apply the file a **second and third**
time with `psql -v ON_ERROR_STOP=1`. All three must exit 0, leave exactly 3 seed rows /
1 trigger / 1 policy, and not duplicate or clobber rows (repeat the pass-2 check where a
seed row was edited first and must survive). Paste the outputs.

## Definition of done

- [ ] Both items implemented as described, as ONE new commit on top of `0fa62bb`.
- [ ] `./gates.sh` passes from the repo root.
- [ ] The three verifications under item 1 demonstrated, with results pasted.
- [ ] Migration applied three times cleanly, with results pasted.
- [ ] Seeded templates still render byte-identically (state how you checked).
- [ ] Live-send gate untouched — show the filtered `git diff` proving it.
- [ ] Append a `## Pass 3` section to `.agent/SUMMARY.md`, keeping passes 1 and 2 intact.
      Say whether the drafted client message needs any change (I expect not).
- [ ] Nothing merged, nothing pushed to main, nothing deployed, migration NOT applied to
      the hosted project.

## Constraints — deliberately NOT in scope

These were all reviewed and consciously left alone. Do **not** fix them, and do not
"tidy" them in passing:

- The surplus-closing-brace case (`Hi {{first_name}}}` → `Hi Dana},`). Cosmetic, visible
  in the preview, already documented as a known limitation.
- `runSendAction(listId, true, '')` taking the no-id branch — `''` is absence of a choice.
- `sendTestEmail`'s missing post-render assertion (secret-gated internal endpoint, never a
  prospect) — unless item 1 makes it a one-line freebie in the same function.
- The AI-generated *subject* preview-fidelity gap.
- The pre-existing `SENDGRID_LIVE` `.trim().toLowerCase()` comparison.
- `lib/call.ts`, `docs/`, `packages/shared/src/database.types.ts`.

Other standing constraints: single pass, no clarifying questions; minimal diff; do NOT
weaken the live-send gate; no new dependencies; no `createServiceClient()` in a Client
Component; additive migration only, never `supabase db push`, never the hosted project.
If gates fail: fix from the output, retry ONCE, then stop and write up the failure.
