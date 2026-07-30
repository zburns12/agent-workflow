# Follow-up spec: LYS-433 audit fixes (pass 2)

- Linear issue: https://linear.app/lysten/issue/LYS-433
- Repo: `~/code/abs/enrichmentPipeline` · this worktree · tier: **A**
- Branch: `agent/abs-template-library` — already holds pass 1 (`e9c8652`). **Commit these
  fixes ON TOP as one additional commit.** Do not rebase, squash, or amend `e9c8652`.
- Read `.agent/SPEC.md` (the original brief) and `.agent/SUMMARY.md` (what pass 1 built)
  before you start. Pass 1 is verified good: gates are green and the seeded template copy
  is byte-identical to what the client sends today. **Do not redesign it.**

## Context

A cross-vendor audit (GPT-5.5) plus an orchestrator review found three defects in pass 1.
All three were confirmed against the code. Everything else in the audit was pre-existing
or out of scope and is deliberately NOT in this pass. Fix exactly these three, nothing else.

This app sends real email to real business prospects. Two of these three are "wrong copy
reaches a prospect" bugs, which is why they block review.

## Fix 1 — `resolveTemplate` silently sends the wrong template (correctness, highest priority)

`apps/web/lib/send.ts:40-45`:

```ts
const picked = templateId ? await getTemplate(templateId) : null;
const tpl = picked ?? (await listTemplates())[0];
```

When an explicit `templateId` is supplied but does not resolve — hard-deleted row, a stale
dropdown in a tab left open, a bad id from any caller — this silently falls back to the
FIRST template and sends copy the sender never picked. No error, real prospect, wrong email.

**Required behaviour:**
- Explicit `templateId` supplied AND resolves → use it (keep the existing "look up
  including archived" behaviour, which is deliberate and correct).
- Explicit `templateId` supplied and does NOT resolve → **throw** a clear error naming the
  problem (e.g. `Template <id> no longer exists — reload the send screen and pick again.`).
  Never fall back.
- No `templateId` supplied → keep today's behaviour: first non-archived, and throw if the
  library is empty.

**Check before you finish:** confirm no caller relies on the old fallback. In particular
`ListDetail.tsx` routes AI-generated copy via `customEmail` with `templateId === undefined`
(the `'generated'` sentinel never reaches `resolveTemplate`), and `sendTestEmail` must still
work. If any caller does pass a non-UUID sentinel expecting a fallback, fix the caller —
do not weaken this throw.

## Fix 2 — the migration is not idempotent, though its own comment claims it is

`supabase/migrations/20260728000000_email_templates.sql:33` (`create trigger
email_templates_set_updated_at`) and `:41` (`create policy "authenticated full access"`)
have no existence guards, while every other statement in the file uses
`if not exists` / `on conflict do nothing`.

These migrations are applied **BY HAND against production, with no CI**. A rerun after an
uncertain or partially-applied manual execution dies on those two lines, which is exactly
when you most need the file to be safely re-runnable.

**Required behaviour:** make the whole file genuinely re-runnable — guard the trigger and
the policy (`drop ... if exists` immediately before `create`, or a `DO`/catalog-check
block; match the house style in `supabase/migrations/`). Still **additive only**: no
dropping of tables, columns, indexes, or data. Dropping and recreating a *policy* or a
*trigger* is fine; dropping data is not. Fix the file's own comment if it overstates.

**Verify, don't assume:** run `supabase db reset` (applies the file from scratch), then
apply the same file a SECOND time against the same database and confirm it succeeds with
no error and does not duplicate the three seeded rows. Paste both results in the summary.

## Fix 3 — user-authored merge fields can reach prospects malformed

`apps/web/lib/send.ts:54`: `render()` matches `/\{\{(\w+)\}\}/g`, so:
- `{{ partner_name }}` (with spaces) does not match and goes out **literally** to a prospect.
- `{{frist_name}}` (typo) resolves via `vars[k] ?? ''` to an **empty string**, silently.

Templates used to be developer-controlled constants; Nick now types them, so this is new
exposure. Note the fix is defence in depth — the preview shows the same output, so he has
a chance to catch it — but a malformed token reaching a prospect must not be possible.

**Required behaviour:**
1. **One shared source of truth for the allowed tokens.** Today the token list is
   effectively duplicated between the `MERGE_FIELDS` chips in `TemplateLibrary.tsx` and the
   `vars` objects in `send.ts`. Export a single list (`packages/shared` or a small module
   `lib/mergeFields.ts` — your call, follow repo convention) and have the chips, the
   validation, and the render vars all read from it. Supported set is exactly:
   `first_name`, `last_name`, `contact_name`, `company_name`, `rep_name`, `partner_name`.
2. **Validate on save**, server-side in `lib/templates.ts` (so it holds regardless of which
   client calls it): reject a subject/body containing an unknown token or a malformed brace
   expression (`{{ spaced }}`, `{{no_close`, `{{}}`, nested braces). The error must name the
   offending token so Nick can fix it — surface it in the existing `ActionResult` error path
   in the templates UI, not as a crash.
3. **Pre-send guard**, once per send BEFORE any HTTP and before the recipient loop: validate
   the resolved subject+body and throw if it carries an unknown/malformed token. Failing the
   whole send early is correct; a half-sent batch is worse. Apply the same check to
   custom/AI-generated copy, which bypasses template validation entirely.
4. **Post-render assertion**: after rendering for a recipient, assert no `{{`-style token
   remains in the subject or body. If one does, do not send to that recipient — record the
   failure the same way other per-recipient failures are recorded.

Keep `render()`'s existing regex semantics for the tokens it already handles — the seeded
copy must continue to render byte-identically. Do not "helpfully" start accepting
`{{ spaced }}` as valid; reject it.

## Definition of done

- [ ] All three fixes implemented as described.
- [ ] `./gates.sh` passes from the repo root in this worktree.
- [ ] `supabase db reset` succeeds AND the migration file applies cleanly a second time
      (both results pasted into the summary).
- [ ] The three seeded templates still render byte-identically — re-verify, since fix 3
      touches the render/validation path. State how you checked.
- [ ] The live-send gate is untouched: `SENDGRID_LIVE === "true"` plus the per-send opt-in,
      with the sandbox downgrade intact. Show the filtered `git diff` proving it.
- [ ] One new commit on top of `e9c8652`. Nothing merged, nothing pushed to main, nothing
      deployed, migration NOT applied to hosted Supabase.
- [ ] Append a `## Pass 2 — audit fixes` section to `.agent/SUMMARY.md` (do not delete the
      pass 1 content): what changed per fix, how you verified each, gate results, and any
      assumption you had to make. Note whether the client message from pass 1 needs any
      wording change as a result of these fixes.

## Constraints

- Single pass, no clarifying questions — make the conservative call and record it.
- **Minimal diff.** Do not refactor beyond these three fixes. Do not touch `lib/call.ts`,
  `docs/`, or `packages/shared/src/database.types.ts` (pass 1 deliberately left the
  generated types stale to avoid unrelated schema drift — that decision stands).
- Do NOT weaken the SendGrid live-send gate, and do not "fix" the pre-existing
  `.trim().toLowerCase() === 'true'` comparison — out of scope for this pass.
- Do NOT add dependencies. Do NOT import `createServiceClient()` into a Client Component.
- Additive migration only. Never `supabase db push`, never target the hosted project.
- If gates fail: fix from the failure output, retry ONCE, then stop and write up what you
  tried and the remaining failure.
