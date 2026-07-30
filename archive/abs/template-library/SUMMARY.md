# SUMMARY — LYS-433 Template Library

Branch `agent/abs-template-library`. Committed, not merged, not pushed to main, not
deployed. **The migration has NOT been applied to the hosted Supabase project** — it
was applied to the local stack only (`supabase db reset`), per the spec.

## What changed, by file

### New

| File | What |
|---|---|
| `supabase/migrations/20260728000000_email_templates.sql` | Additive-only migration: `public.email_templates` (id/name/subject/body/tag/archived/created_at/updated_at) + `updated_at` trigger + `archived` index, RLS enabled with the same `"authenticated full access"` policy the other tables use, `email_sends.template_id uuid null references email_templates(id) on delete set null` + index, and a seed of the three existing templates at **fixed literal UUIDs** (`1111…`, `2222…`, `3333…`) with `on conflict (id) do nothing`. No drop/truncate/rewrite of existing rows. |
| `apps/web/lib/templates.ts` | Data layer mirroring `lib/reps.ts`: `listTemplates` (non-archived by default), `getTemplate` (archived included; returns `null` for a non-UUID id such as the `'generated'` sentinel), `createTemplate`, `updateTemplate`, `duplicateTemplate`, `setTemplateArchived`, plus `lastUsedTemplateId()` for the default-to-last-used behaviour. Trims input and rejects a blank name/subject/body. |
| `apps/web/app/templates/page.tsx` | `force-dynamic` server page; loads templates (archived included) + the first active rep for the preview's `{{rep_name}}`; same "Not connected" error card as `/reps`. |
| `apps/web/app/templates/actions.ts` | `'use server'` actions returning `ActionResult<T>`; each revalidates `/templates` **and** `/lists` so a renamed/archived template can't linger in a cached send selector. |
| `apps/web/app/templates/TemplateLibrary.tsx` | Client component: list view (name, subject, campaign type, last edited, archived badge), search, show/hide archived, create/edit modal with name + free-form tag + subject + body, six clickable merge-field chips that insert at the cursor in whichever field was last focused, live preview pane against sample data, duplicate, archive/restore. Plain textarea + the repo's inline-style approach — **no new dependencies**. |

### Modified

- `apps/web/lib/send.ts` — the hardcoded `TEMPLATES` array, `DEFAULT_TEMPLATE_ID` and the local `getTemplate()`/`EmailTemplate` are gone. Replaced by `resolveTemplate()` (explicit id wins, looked up *including* archived so a template archived between preview and send still sends the copy the sender reviewed; else first non-archived; throws if the library is empty rather than sending blank copy) and `defaultTemplateId()` (last-used if still selectable, else first). Both preview builders now source non-archived templates from the DB. `partner_name` added to the render vars everywhere, fed by a new trailing `partnerName?` parameter on `sendList`/`sendFollowUp` (blank → `your AT&T rep`). All **four** `email_sends` inserts (sent + failed paths of both send functions) now record `template_id`; custom/AI-generated copy records `null`. `sendTestEmail` uses the same resolver.
- `apps/web/app/lists/[id]/sendActions.ts` — `runSendAction` / `runFollowUpSendAction` pass `partnerName` through. Live-gate comments and behaviour untouched.
- `apps/web/app/lists/[id]/ListDetail.tsx` — **Partner name** input on both pre-send panels (initial send and follow-up), each with its own state, reset when the modal opens, passed to the send action. New `fillPartner()` fills `{{partner_name}}` in the preview live as you type. `templateId === 'generated'` sentinel path preserved untouched.
- `apps/web/app/_components/Nav.tsx` — `Templates` tab between Lists and Reps.
- `packages/shared/src/index.ts` — new `EmailTemplate` row type; `template_id: string | null` added to `EmailSend`.

Send-time `subject` / `body_preview` snapshotting is unchanged, so editing a template
does not alter recorded history (verified — see below).

## Gate results

`./gates.sh` from the repo root — **green on the second run**.

```
── gate: lint ──      PASS
── gate: typecheck ── PASS
── gate: test ──      (none configured)
```

First run failed typecheck with two `TS2339: Property 'company_name' does not exist`
errors in `send.ts`: spreading a `Record<string, string> | null` into a new object
literal collapsed the index signature, so `vars.company_name` no longer resolved. Fixed
by annotating the two preview `vars` objects as `Record<string, string>`. No retry
budget was needed beyond that.

### Verification beyond the gates

The gates can't catch the failure modes that matter here (malformed merge rendering on
a real send, a weakened live-send gate), so I also ran:

1. **Seed fidelity** — script-diffed the three seeded bodies/subjects against the
   pre-change `TEMPLATES` array at `git show HEAD:apps/web/lib/send.ts`: byte-identical,
   with `[AT&T Rep]` → `{{partner_name}}` as the single intended change. Re-checked after
   `supabase db reset` by reading the rows back out of Postgres.
2. **Migration applies locally** — `supabase db reset` applied all seven migrations
   cleanly; three template rows present, `email_sends.template_id` readable.
3. **Send path, 27 assertions, simulate mode** — a throwaway `ts-node` script (deleted
   afterwards; `git status` verified clean) exercised the real `send.ts` against local
   Postgres with `SENDGRID_API_KEY` deleted, so `resolveSendMode()` returned `simulate`
   and `sendOne()` made **no HTTP call at all**. Confirmed: preview offers the 3 DB
   templates and leaves `{{partner_name}}` for the client; `email_sends.template_id`
   recorded on initial and follow-up sends; `null` for AI-generated copy; partner name
   trimmed and substituted (`…dedicated rep Dana Whitfield.`); blank partner name falls
   back to `your AT&T rep`; no `{{` left in any sent body; archived templates hidden from
   the selector but still sendable by explicit id and readable for history; default
   follows last-used and falls off an archived template; create/edit/duplicate/validation
   behave; editing a template left the earlier send row's `subject`/`body_preview`
   untouched; `getTemplate('generated')` returns `null` instead of a DB error.
4. **Build + render** — `next build` clean (`/templates` correctly `ƒ` dynamic, so no
   server-only import leaked into the client bundle). Started the built app against the
   *local* DB and fetched `/templates` (200, all three templates + nav tab present, no
   "Not connected" card) and `/lists/[id]` (200) with a temporary fixture list that was
   deleted afterwards.
5. **Live-send gate** — `git diff` of `send.ts` filtered for `live|sandbox|SENDGRID`
   produces no changes to `liveAvailable()`, `liveAllowedForList()`, `resolveSendMode()`
   or the `requested === 'live' && !liveAllowedForList(list)` downgrade. The only
   signature changes are the appended `partnerName?` parameter. Gate intact.

## Assumptions beyond the spec

The spec's ten assumptions were all followed as written. Additional calls I had to make:

1. **A send with no templates in the library throws** ("No email template available —
   create one on the Templates page first") rather than sending blank copy. The old code
   always had a constant to fall back to; the DB can be empty.
2. **An explicitly-picked archived template still sends.** If a template is archived
   between preview and send, `resolveTemplate` resolves it by id anyway, so the recipient
   gets the copy the sender actually reviewed rather than a silent swap to different copy.
   Archived templates are still absent from both selectors and from the default.
3. **`{{partner_name}}` is left unrendered in server-built previews** and filled
   client-side (`fillPartner`) from the input, so the preview updates as you type instead
   of needing a server round-trip per keystroke. Both sides use the same
   `your AT&T rep` fallback, so preview matches what goes out.
4. **Blank partner name → `your AT&T rep`**, not an empty string, so the sentence never
   reads "…your AT&T dedicated rep ." Nothing forces the field to be filled: it would be
   the only required field on the send screen, and the fallback reads fine.
5. **Templates are ordered by `created_at` ascending** (not by name like `reps`). This
   preserves the familiar Partner intro → pricing → Internet Air order in the send
   selector and keeps "first non-archived" as today's default template.
6. **`packages/shared/src/database.types.ts` was left alone.** It's generated by
   `npm run db:types`, is already stale relative to two earlier migrations, and is
   imported by nothing. Regenerating it would have pulled unrelated schema drift into this
   diff. Worth a separate regeneration pass.
7. **The seeded `tag` values are `null`.** The campaign-type buckets aren't defined yet
   (spec assumption 4), so inventing labels for Nick's existing three seemed worse than
   leaving the column empty for him to fill.
8. **`docs/` was not updated.** `docs/repSendPrompt.md` and `docs/repSendDataModel.md`
   describe the send flow; no doc changes were in scope and I kept the diff minimal.
9. **`lib/call.ts` still holds hardcoded phone scripts.** Those are the spoken versions
   of the three email templates, but the issue is about email templates and moving call
   scripts into the table would change the call flow's shape. Left as-is.

## Deploy note for Zach

The migration is local-only. At deploy: apply
`supabase/migrations/20260728000000_email_templates.sql` to the hosted project. It is
additive and idempotent (`if not exists` / `on conflict do nothing`), and the fixed seed
UUIDs mean hosted and local end up with identical template ids. Until it's applied, the
send screens on the hosted app will fail to load templates — the app and the migration
have to ship together.

## Drafted share-with-client message for Nick

> **Subject: Your email templates are now yours to edit**
>
> Hi Nick,
>
> There's a new **Templates** tab at the top of the dashboard, next to Lists and Reps.
> Your three email scripts — Partner intro, AT&T pricing & promos, and Internet Air —
> are already in there, word for word. You can now edit any of them yourself, and the
> change shows up on the Send screen immediately. No more waiting on us for a wording
> tweak.
>
> What you can do on that page:
>
> - **Edit** any template. As you type, the panel on the right shows exactly how the
>   email will look to a recipient.
> - **New template** to write one from scratch, or **Duplicate** an existing one when you
>   want a variation without touching the original.
> - **Archive** anything you're not using. It disappears from the Send screen but stays
>   on file, so your past sends still make sense.
> - Tag each template with a **campaign type** — it's a free text field, so use whatever
>   labels you and Britt settle on.
>
> The blue chips under the editor are your merge fields: click one and it drops into your
> email wherever your cursor is. `{{first_name}}`, `{{company_name}}`, `{{rep_name}}` and
> so on get filled in per recipient when you send.
>
> **One thing that's changed for the better:** you know how you'd hand-edit `[AT&T Rep]`
> in the partner intro before each send? That's now a merge field called
> `{{partner_name}}`, and the Send screen has a **Partner name** box where you type that
> person's name once. It fills in everywhere in the email, and the preview updates as you
> type. If you leave it blank it just reads "your AT&T rep," so nothing breaks.
>
> Two things worth knowing:
>
> - Editing a template only affects emails you send from then on. Emails already sent keep
>   the exact wording they went out with, so your history stays accurate.
> - We're now recording which template each email used. That's the groundwork for the
>   reporting you asked about — being able to see which script actually gets opens.
>
> Have a click around and let me know if anything reads wrong or is missing.

---

## Pass 2 — audit fixes

Three defects from the cross-vendor audit (GPT-5.5) + orchestrator review, fixed on top
of `e9c8652` as ONE new commit. Nothing else in the audit was in scope. Not merged, not
pushed to main, not deployed. **The migration still has NOT been applied to the hosted
Supabase project** — local stack only.

### Fix 1 — `resolveTemplate` no longer falls back silently

`apps/web/lib/send.ts`. Split the one-line `picked ?? listTemplates()[0]` into two
explicit branches:

- **Explicit `templateId` supplied** → looked up via `getTemplate` (archived included,
  unchanged and deliberate). If it does not resolve, **throws**
  `Template <id> no longer exists — reload the send screen and pick again.` Never falls
  back — a hard-deleted row or a stale dropdown in a tab left open used to send a real
  prospect the first template in the library, silently.
- **No `templateId`** → first non-archived, throwing `No email template available …`
  when the library is empty. Unchanged from pass 1.

**Callers checked.** `runSendAction`/`runFollowUpSendAction` → `sendList`/`sendFollowUp`
and `sendTestEmail` are the only callers. `sendTestEmail` passes no id (unchanged path).
`ListDetail.tsx` was the one caller that could hand a non-UUID to the server: the
`'generated'` sentinel only reaches `resolveTemplate` if `genEmail` were ever null while
`templateId === 'generated'`. That is unreachable today (both are set and cleared
together), but rather than weaken the throw I fixed the caller as FIXES.md directs —
`runSend` now strips both `'generated'` and the empty initial value to `undefined`, so
only a real id crosses the boundary. The sentinel path itself is untouched.
The follow-up path never generates copy, so `followUpTemplateId` is either a real id or
`''` (falsy → the no-id branch); left alone.

### Fix 2 — the migration is now genuinely re-runnable

`supabase/migrations/20260728000000_email_templates.sql`. The two statements with no
`if not exists` form are now guarded with `drop … if exists` immediately before the
`create` — the pattern FIXES.md allows, since `supabase/migrations/` has no existing
guard precedent to match:

```sql
drop trigger if exists email_templates_set_updated_at on public.email_templates;
create trigger email_templates_set_updated_at before update on public.email_templates …

alter table public.email_templates enable row level security;   -- already idempotent
drop policy if exists "authenticated full access" on public.email_templates;
create policy "authenticated full access" on public.email_templates …
```

Those are the only `drop`s in the file and they touch no table, column, index or row.
Still additive-only. The header comment, which previously claimed nothing was ever
dropped, now says exactly what is dropped and why, and states the re-run guarantee
explicitly (it previously overstated idempotency while two statements would have failed).

#### Verification — both results, as required

**1. `supabase db reset` (applies the file from scratch):**

```
Applying migration 20260728000000_email_templates.sql...
NOTICE (00000): trigger "email_templates_set_updated_at" for relation "public.email_templates" does not exist, skipping
NOTICE (00000): policy "authenticated full access" for relation "public.email_templates" does not exist, skipping
Seeding data from supabase/seed.sql...
Finished supabase db reset on branch main.
```

**2. The same file applied a SECOND time to the same database** (`psql -v ON_ERROR_STOP=1
-f -`, i.e. it aborts on any error — the same way a hand-applied rerun would):

```
NOTICE:  relation "email_templates" already exists, skipping
CREATE TABLE
NOTICE:  relation "email_templates_archived_idx" already exists, skipping
CREATE INDEX
DROP TRIGGER
CREATE TRIGGER
ALTER TABLE
DROP POLICY
CREATE POLICY
NOTICE:  column "template_id" of relation "email_sends" already exists, skipping
ALTER TABLE
CREATE INDEX
NOTICE:  relation "email_sends_template_id_idx" already exists, skipping
INSERT 0 0
psql exit code: 0
```

`INSERT 0 0` = no seed rows duplicated. State after the second apply:

```
 templates | distinct_ids        triggers      policies
-----------+--------------              1             1
         3 |            3
```

…and the three `subject`/`body` md5s were identical before and after the rerun.
**Third apply, after simulating an edit Nick might have made** (`update email_templates
set body = 'Nick edited this.'`): exit code 0, still 3 rows, body still
`Nick edited this.` — `on conflict (id) do nothing` does not clobber his edits.
(Pre-pass-2, both the first-listed statements would have aborted the rerun with
`ERROR: trigger "email_templates_set_updated_at" … already exists`.)

### Fix 3 — user-authored merge fields can no longer reach prospects malformed

**New `apps/web/lib/mergeFields.ts`** — one client-safe, dependency-free module (same
convention as the existing `lib/outreachTypes.ts`, which is already value-imported by a
client component). Chose this over `packages/shared` because the send path, the
validation and the chips all live in `apps/web`, and `packages/shared` is types-only.
It exports:

- `MERGE_FIELDS` — the authoritative list: `first_name`, `last_name`, `contact_name`,
  `company_name`, `rep_name`, `partner_name`, each with its chip label, tooltip and
  preview sample. `MERGE_FIELD_KEYS`, `mergeToken()`, `SAMPLE_VARS` derive from it.
- `MergeVars` = `Record<MergeFieldKey, string>` — an **exact** record, not an index
  signature, so a render site that omits a field is a type error rather than a silently
  blank line in a prospect's email.
- `render()` — moved verbatim from `send.ts`, **same regex** `/\{\{(\w+)\}\}/g`. Now the
  single renderer used by the send path, both previews and the Templates page (which had
  its own copy).
- `findMergeFieldProblems()` / `mergeFieldError()` / `assertMergeFields()` — validation.
- `firstUnrenderedToken()` — the post-render check.

Wired up as the four required behaviours:

1. **One source of truth.** `TemplateLibrary.tsx`'s local `MERGE_FIELDS`, `SAMPLE` and
   `render` are deleted; it imports all three. Chips render `mergeToken(f.key)`, so what
   a chip inserts is by construction what validation accepts and `render` fills.
2. **Validate on save**, server-side in `lib/templates.ts` `clean()` — so it holds for
   `createTemplate`, `updateTemplate` and `duplicateTemplate` regardless of caller. The
   thrown message names the offending token and lists the legal ones; it surfaces through
   the existing `ActionResult` error path into `formError` in the modal (no crash).
3. **Pre-send guard** — `assertSendableCopy(template)` in `sendList`, `sendFollowUp` and
   `sendTestEmail`, immediately after the template resolves and **before** the list
   lookup, the recipient loop and any HTTP. Because it runs on the resolved
   `RenderableTemplate`, it covers AI-generated/custom copy, which bypasses save-time
   validation entirely. The whole send fails; nothing half-sends.
4. **Post-render assertion** — inside each recipient's existing `try`, before `sendOne`:
   `firstUnrenderedToken(subject) ?? firstUnrenderedToken(text)` throws if any `{{`
   survived. Throwing there means the failure is recorded through the *existing*
   per-recipient failure path (a `status:'failed'` `email_sends` row with `error_detail`,
   contact marked `failed`, `failed++`) with no new bookkeeping, and no HTTP for that
   recipient.

**What counts as malformed:** any `{{` that is not exactly `{{known_key}}`. So
`{{ spaced }}`, `{{no_close`, `{{}}`, `{{{nested}}}`, `{{first name}}` are rejected, and
`{{frist_name}}` / `{{FIRST_NAME}}` are rejected as unknown. `{{ spaced }}` is
deliberately NOT accepted as valid. A lone `{` or `}` is prose, not a token attempt —
`render` never touched it, and rejecting it would fail legitimate copy.

### Verification

`./gates.sh` from the repo root — **green on the first run**, and re-run green after all
edits and after the DB was reset:

```
── gate: lint ──      PASS
── gate: typecheck ── PASS
── gate: test ──      (none configured)
```

Gates cannot catch any of these three failure modes, so beyond them:

1. **Seeded templates still render byte-identically — 61 assertions.** A throwaway node
   script (scratchpad, not in the repo) read the three seeded rows back out of local
   Postgres after `supabase db reset` and:
   - byte-compared each `subject`/`body` against the pre-change `TEMPLATES` constant at
     `git show e9c8652~1:apps/web/lib/send.ts` — identical, with `[AT&T Rep]` →
     `{{partner_name}}` as the single intended change (re-verified, since fix 3 touched
     this path);
   - rendered all six strings through the **new** `mergeFields.render()` and through a
     verbatim copy of the **old** `send.ts` renderer across three var sets (normal,
     all-fallback, and one with accents/apostrophes/`&`/curly quotes) — **identical
     output in all 18 comparisons**;
   - confirmed the new validation reports zero problems on all seeded copy (no false
     rejection of Nick's existing scripts) and that no token survives rendering;
   - confirmed each malformed/unknown case from FIXES.md is rejected *and* that the error
     message contains the offending token.
2. **Send path, 38 assertions, simulate mode.** A throwaway `ts-node` script (deleted;
   `git status` verified clean) exercised the real `send.ts` against local Postgres with
   `SENDGRID_API_KEY` unset, so `resolveSendMode()` returned `simulate` and `sendOne()`
   made **no HTTP call at all** — asserted first, including `resolveSendMode(true) ===
   'simulate'`. The fixture list was named so it does *not* match the live allowlist.
   Confirmed: an unresolvable explicit id throws and writes **zero** `email_sends` rows
   with contacts left `pending` (the pass-1 bug would have sent template #1); the
   `'generated'` sentinel as an id also throws rather than falling back; an explicit id
   that resolves sends *that* template's copy even when archived; no id → first
   non-archived, `template_id` still recorded; an empty library throws; `{{ spaced }}` /
   unknown-token AI copy fails the whole send on both `sendList` and `sendFollowUp` with
   no rows written and contacts untouched; clean AI copy still sends with
   `template_id = null` and the partner name substituted; a contact whose *company name*
   contains `{{oops}}` (copy clean, so only the post-render check can catch it) is not
   sent and is recorded as a normal per-recipient failure with
   `Unrendered merge field …` in `error_detail`, while the other recipient sends fine;
   save-time validation rejects spaced/unknown/`{{}}`/nested on create *and* update and
   leaves the stored row unchanged; valid copy using all six tokens saves; follow-up
   sends record `template_id`; `sendTestEmail` still works.
3. **Build + render.** `next build` clean; `/templates` still `ƒ` (dynamic), and the
   `/templates` client chunk contains all six merge-field keys and the preview sample but
   **no** `SERVICE_ROLE` / `createServiceClient` / `next/headers` — the new module is
   client-safe and nothing server-only leaked. Started the built app against the *local*
   DB: `GET /templates` → 200 with all three templates and no "Not connected" card.
4. **Live-send gate untouched.** Filtered diff, as required:

   ```
   $ git diff -U0 apps/web/lib/send.ts | grep -E '^[+-]' | grep -vE '^(\+\+\+|---)' \
       | grep -iE 'live|sandbox|SENDGRID'
   +// The supported merge fields, the renderer and the token validators all live in
   ```

   The single hit is a comment containing the word "live". Zero changed lines touch
   `liveAvailable`, `liveAllowedForList`, `resolveSendMode`, `sandbox_mode`,
   `SENDGRID_LIVE` or `LIVE_SEND_LIST_NAMES` (grep count: 0). The
   `SENDGRID_LIVE === "true"` backstop, the per-send UI opt-in and the
   `requested === 'live' && !liveAllowedForList(list)` sandbox downgrade are all
   byte-identical. The pre-existing `.trim().toLowerCase() === 'true'` comparison was
   left alone, per FIXES.md.

### Assumptions and conservative calls

1. **A lone `{` or `}` is not a merge-field attempt.** FIXES.md enumerates double-brace
   cases; `render` never touched single braces, and rejecting them would fail legitimate
   prose (and could block an AI-generated send over a stray brace). Only `{{` is treated
   as a token attempt. A mirror typo like `{first_name}}` is therefore *not* rejected —
   it renders literally and is visible in the preview. Cheap to tighten later if it ever
   happens.
2. **Duplicating a template now revalidates its copy.** `duplicateTemplate` goes through
   `createTemplate` → `clean()`, so duplicating a row that somehow holds a bad token
   fails with the same named error. Correct — better than propagating bad copy — but it
   is a behaviour change on a path FIXES.md did not name.
3. **`sendTestEmail`'s vars are now complete.** Typing them as `MergeVars` forced
   `first_name`/`last_name`, which that path never supplied — so the smoke test used to
   render `Hello {{first_name}},` as `Hello ,`. It now renders `Hello there,`, matching
   what `nameParts(null)` produces on a real send. This is the one place output changed,
   it is an internal smoke test to an operator-supplied address (never a prospect, and it
   writes no `email_sends`), and preserving the old output would have meant deliberately
   keeping a defect. The three seeded templates' *prospect-facing* rendering is unchanged
   and byte-verified above.
4. **`render` moved rather than being duplicated a third time.** FIXES.md asked for one
   source of truth for the tokens; leaving three copies of the renderer (send, preview,
   Templates page) around that list would have re-created the same drift. The regex is
   byte-identical and the equivalence is proven by test 1 above.
5. **No client-side pre-save validation added.** FIXES.md says to surface the error
   through the existing `ActionResult` path, which the server throw already does. Adding
   a second copy of the check in the browser would be exactly the duplication fix 3 is
   about.
6. **`{{partner_name}}` still renders back to itself in server-built previews** (pass-1
   behaviour, filled client-side by `fillPartner`). Previews do not go through the
   post-render assertion — only real sends do — so this is unaffected.
7. **Out of scope, untouched as directed:** `lib/call.ts`, `docs/`,
   `packages/shared/src/database.types.ts`, the `.trim().toLowerCase()` comparison, and
   everything else the audit raised.

### Does the pass-1 client message need rewording?

**No.** Nothing Nick sees on the Templates page changed: same chips, same labels, same
preview, same buttons. The two new behaviours are both failure paths he only meets if he
makes a mistake — a clear inline error when he saves a mistyped merge field, and a
"reload and pick again" error if he sends from a screen whose template was deleted out
from under it. Neither is worth pre-explaining, and both make the message's promise ("the
panel on the right shows exactly how the email will look") more true than it was. The
message can go out as drafted.

One small addition worth making *if* you want it, appended to the merge-field paragraph:

> If you mistype one of these, the page will tell you when you save instead of letting a
> half-finished `{{tag}}` go out in a real email.

### Deploy note for Zach (updated)

Unchanged from pass 1, except that the migration's idempotency claim is now true rather
than aspirational: applying
`supabase/migrations/20260728000000_email_templates.sql` to the hosted project is safe to
re-run if the first attempt is interrupted or its outcome is uncertain (verified above by
applying it three times, including once over a modified seed row). Still local-only right
now. The app and the migration must ship together.

---

## Pass 3

Two items from `.agent/FIXES2.md`, on top of `0fa62bb` as ONE new commit. Nothing else
touched — the deliberately-out-of-scope list in FIXES2.md was left alone, including in
passing. Not merged, not pushed to main, not deployed. **The migration still has NOT been
applied to the hosted Supabase project** — local stack only.

Diff is two files: `apps/web/lib/send.ts` (+31 lines, 29 of them comment) and
`supabase/migrations/20260728000000_email_templates.sql`.

### Item 1 — a brace in the operator-typed Partner name no longer burns the whole list

`apps/web/lib/send.ts`. New `assertSendablePartnerName(partner)`, called in `sendList` and
`sendFollowUp` immediately after `assertSendableCopy(template)` and the line that resolves
the partner value — i.e. **before** the list lookup, before any contact or list status
write, before the recipient loop, and before any HTTP:

```ts
const partner = (partnerName ?? '').trim() || 'your AT&T rep';
assertSendablePartnerName(partner);
```

It throws `The Partner name contains {{East}}, which looks like a merge field — merge
fields aren't filled inside the Partner name, so remove the braces and send again.
Nothing has been sent.` — naming the field (`Partner name`) and the offending token, and
surfacing through the existing `ActionResult` error path in `runSendAction` /
`runFollowUpSendAction` onto the pre-send screen. No caller change was needed.

The post-render assertion at the old `send.ts:331` (now `:361`) is **unchanged and still
inside the per-recipient `try`**, as a backstop that should now never fire for a send-wide
value.

**The predicate is `firstUnrenderedToken` (any `{{`), not `assertMergeFields`.** The
partner name is a substituted *value*, not copy, so no merge field is legal inside it:
`render()` does not re-scan what it substitutes, so even a well-formed, known
`{{first_name}}` typed into that box would survive to the backstop literally.
`assertMergeFields` would have waved it through. Using the same predicate as the backstop
is what makes "this can never fire for a send-wide value" true rather than approximate.

**Scope boundary held.** Only the send-wide operator input is pre-validated. No
pre-validation was added for per-recipient data — contact names, enriched company names.
A company record containing `{{oops}}` still fails only its own recipient, through the
existing post-render path, and case 2 below proves it.

`sendTestEmail` takes **no** partner value (it hardcodes `partner_name: 'your AT&T rep'`,
a constant, in its `vars`), so per FIXES2.md's "*and `sendTestEmail` if it takes a partner
value*" there was nothing to add there. Its missing post-render assertion was therefore
not a one-line freebie in the same function, and was left alone as directed.

#### Verification — simulate mode, 48 assertions, all pass

A throwaway `ts-node` script (`apps/web/__pass3check.ts`, deleted afterwards; `git status`
verified clean) exercised the real `send.ts` against local Postgres with
`SENDGRID_API_KEY` unset. Simulate mode was **asserted first**, before any fixture was
created, including that a live request cannot escalate:

```
── 0. simulate mode (asserted BEFORE anything runs) ──
  ok   SENDGRID_API_KEY is unset
  ok   resolveSendMode(false) (expected "simulate", got "simulate")
  ok   resolveSendMode(true) — cannot escalate without a key (expected "simulate", got "simulate")
```

So `sendOne()` made **no HTTP call at all**. Fixture list names
(`Pass3 fixture — partner name validation`, `Pass3 fixture — poisoned company name`) do
not match the `/send test/i` live allowlist.

**Case 1 — bad partner name → send throws, zero rows, contacts still pending, list
unchanged, corrected retry sends:**

```
── 1. bad partner name → send never starts ──
  ok   sendList with partner name "Sales {{East}}" — threw: The Partner name contains {{East}}, …
  ok   error names the field ("Partner name")
  ok   error names the problem (the offending token)
  ok   ZERO email_sends rows written (expected 0, got 0)
  ok   every contact still pending (expected "{\"pending\":2}", got "{\"pending\":2}")
  ok   list status unchanged (expected "ready", got "ready")
  ok   sendFollowUp with the same bad partner name — threw: The Partner name contains {{East}}, …
  ok   follow-up error names the field
  ok   still ZERO email_sends rows after the follow-up attempt (expected 0, got 0)

── 1b. corrected retry sends normally (same list, nothing to reset) ──
  ok   retry ran in simulate mode (expected "simulate", got "simulate")
  ok   retry sent both contacts (expected 2, got 2)
  ok   retry failed none (expected 0, got 0)
  ok   two email_sends rows written by the retry (expected 2, got 2)
  ok   both rows status=sent
  ok   both rows record template_id
  ok   partner name substituted (trimmed)
  ok   no {{ left in subject or body
  ok   both contacts now sent (expected "{\"sent\":2}", got "{\"sent\":2}")
  ok   list status complete after the successful send (expected "complete", got "complete")
```

The retry needed **no DB reset** — that is the whole point: the contacts were never
touched, so the operator fixes the typo and sends.

**Case 2 — per-recipient data with `{{oops}}` fails only its own recipient** (clean copy,
clean partner name, two contacts in one list, one with company name
`Charlie {{oops}} Corp`):

```
── 2. per-recipient data with {{oops}} fails ONLY its own recipient ──
  ok   one recipient sent (expected 1, got 1)
  ok   one recipient failed (expected 1, got 1)
  ok   two email_sends rows (one sent, one failed) (expected 2, got 2)
  ok   poisoned-company recipient recorded as failed (expected "failed", got "failed")
  ok   recorded the existing way: error_detail = "Unrendered merge field {{oops}} — not sent to this recipient."
  ok   failed row still records template_id (expected "11111111-…", got "11111111-…")
  ok   the OTHER recipient sent fine (expected "sent", got "sent")
  ok   the other recipient got clean copy
  ok   only the poisoned row is failed (expected "failed", got "failed")
  ok   the clean row in the same list sent (expected "sent", got "sent")
```

Recorded exactly the existing way — a `status:'failed'` `email_sends` row with
`error_detail`, contact marked `failed`, no new bookkeeping. One bad row, one blocked
recipient.

**Case 3 — a normal send end to end, `template_id` still recorded** (initial send covered
by 1b above: 2 rows, both `template_id = 11111111-1111-4111-8111-111111111111`; follow-up
path also checked):

```
── 3. a normal send end to end, template_id recorded (follow-up path too) ──
  ok   follow-up ran in simulate mode (expected "simulate", got "simulate")
  ok   follow-up sent one (expected 1, got 1) / failed none (expected 0, got 0)
  ok   follow-up added one more email_sends row (expected 3, got 3)
  ok   follow-up row status=sent · records template_id · substituted the partner name
  ok   no {{ in the follow-up body

── 3b. blank partner name still falls back (not a rejection) ──
  ok   blank partner name still sends (expected 1, got 1)
  ok   blank fell back to "your AT&T rep"
```

**Pre-fix comparison, same script against a stashed `send.ts`** (`git stash push
apps/web/lib/send.ts`, run, `git stash pop`) — confirming the fix addresses the state
corruption FIXES2.md describes rather than a hypothetical:

| | pass 2 (`0fa62bb`) | pass 3 |
|---|---|---|
| `sendList` with `Sales {{East}}` | returns `{sent:0, failed:2}` | **throws**, returns nothing |
| `email_sends` rows written | 2, both `failed` | **0** |
| contact `send_status` | `["failed","failed"]` | **`["pending","pending"]`** |
| list status | `complete` | **`ready`** (unchanged) |
| corrected retry | `{sent:0}` — no pending rows left | **`{sent:2}`** |

### Item 2 — the migration's drop/create window is closed

`supabase/migrations/20260728000000_email_templates.sql`. The trigger and the policy are
now created **only when absent**, via catalog-guarded `do` blocks — `pg_trigger` (with
`not tgisinternal`) and `pg_policies`. The two `drop … if exists` statements are gone, so
the file now contains **no drop of anything**: no table, column, index, row, trigger or
policy. Still additive-only, still re-runnable. No `begin`/`commit` added, as directed.

The header comment was rewritten to say this, and it records the tradeoff FIXES2.md asked
for explicitly: because the objects are created only when absent, **editing the trigger or
policy definition in this file has no effect on a re-run** — a change to either must
arrive as a NEW migration file. It also states why (the old drop/create pair applied edits
on a re-run but left a window where an interrupted hand-run could leave the table with no
`updated_at` trigger, or no RLS policy at all).

#### Verification — three applies, all exit 0

**Apply #1 — `supabase db reset`, from scratch:**

```
Applying migration 20260724000000_intake_review_gate.sql...
Applying migration 20260728000000_email_templates.sql...
Seeding data from supabase/seed.sql...
Finished supabase db reset on branch main.
```

(No `does not exist, skipping` notices any more — the `do` blocks skip silently instead of
announcing a no-op drop.) State: `templates|distinct_ids|triggers|policies|copy_md5` →
`3|3|1|1|372826091871b1a5ec33aa2b642fbd38`.

**Apply #2 — the same file against the same database, `psql -v ON_ERROR_STOP=1 -f -`
(aborts on any error, i.e. the honest equivalent of Zach's hand-apply):**

```
psql:<stdin>:54: NOTICE:  relation "email_templates" already exists, skipping
CREATE TABLE
psql:<stdin>:55: NOTICE:  relation "email_templates_archived_idx" already exists, skipping
CREATE INDEX
DO
ALTER TABLE
DO
psql:<stdin>:101: NOTICE:  column "template_id" of relation "email_sends" already exists, skipping
ALTER TABLE
psql:<stdin>:102: NOTICE:  relation "email_sends_template_id_idx" already exists, skipping
CREATE INDEX
INSERT 0 0
psql exit code: 0
```

`INSERT 0 0` = no seed row duplicated. State after: `3|3|1|1|372826091871b1a5ec33aa2b642fbd38`
— identical `copy_md5`, so nothing was clobbered.

**Apply #3 — after simulating an edit Nick made** (`update email_templates set
body='Nick edited this.' where id='1111…'`), repeating the pass-2 check:

```
-- oids BEFORE apply #3:  17938|17939        (trigger_oid|policy_oid)
DO … ALTER TABLE … DO … INSERT 0 0
psql exit code: 0
-- oids AFTER apply #3:   17938|17939        ← identical: the existing objects were left
                                               alone, not dropped and recreated
-- state AFTER apply #3:  3 templates | 1 trigger | 1 policy | body = "Nick edited this."
```

The unchanged OIDs are the direct evidence for "no run ever removes an existing object" —
under the pass-2 drop/create the policy and trigger got new OIDs on every apply. Nick's
edit survived (`on conflict (id) do nothing`).

**And the guard is not inert** — dropped the trigger and the policy by hand
(`0|0`), re-applied the file (exit 0), both came back (`1|1`). So a database that is
*missing* them is still repaired by a re-run; only an *existing* object is left untouched.

### Gate results

`./gates.sh` from the repo root — **green on the first run**, after the throwaway scripts
were deleted. No retry needed.

```
── gate: lint ──      PASS
── gate: typecheck ── PASS
── gate: test ──      (none configured)

── gates summary ──
lint: pass
typecheck: pass
```

### Seeded templates still render byte-identically

Re-verified rather than assumed, with a second throwaway script (also deleted) — 28
assertions, all pass:

1. **The migration's seed statement is byte-identical to `0fa62bb`** — md5 of everything
   from `insert into public.email_templates` onward: `cdd46a43a44c65d7ea0e443075729a94`
   at both revisions. Pass 3's migration diff is confined to the header comment, the
   trigger block and the policy block.
2. **The renderer is untouched** — `git diff 0fa62bb -- apps/web/lib/mergeFields.ts` is
   empty, so `render()`, its regex and the validators are unchanged.
3. **What is actually in Postgres matches**, after all three applies: all three rows'
   `subject` and `body` byte-equal the migration literals (body md5s
   `83bf0a40…` / `16b0e543…` / `7450eabb…`).
4. **Rendered output is identical** — each of the three DB rows rendered against the
   `0fa62bb` literals across 3 var sets (normal; all-fallback; one with accents,
   apostrophes, `&` and curly quotes): 9/9 identical md5s, and no `{{` survives any
   render. On top of that, case 1b above sent the real Partner intro copy through the real
   send path and asserted no `{{` in the delivered subject or body.

### Live-send gate untouched

```
$ git diff -U0 apps/web/lib/send.ts | grep -E '^[+-]' | grep -vE '^(\+\+\+|---)' \
    | grep -iE 'live|sandbox|SENDGRID'
+ *  the post-render backstop. That backstop lives inside the per-recipient try, which
```

The single hit is a comment line containing the word "lives". Changed lines matching
`liveAvailable|liveAllowedForList|resolveSendMode|sandbox_mode|SENDGRID_LIVE|LIVE_SEND_LIST_NAMES|requestLive`:
**0**. `liveAvailable()`, `liveAllowedForList()`, `resolveSendMode()`, the
`requested === 'live' && !liveAllowedForList(list)` sandbox downgrade and the
`sandbox_mode` payload are byte-identical. The pre-existing `.trim().toLowerCase()`
comparison was left alone, per FIXES2.md. No function signature changed in this pass.

### Assumptions and conservative calls

1. **The predicate is "any `{{`", not "an invalid token"** — see the reasoning under item
   1. It also means the guard is exactly as strict as the backstop it protects, no more.
2. **The *resolved* partner value is validated** (after `.trim()` and the
   `your AT&T rep` fallback), because that is the string actually substituted. A blank or
   whitespace-only Partner name is therefore still fine, not a rejection — verified (3b).
3. **No client-side pre-check added in `ListDetail.tsx`.** The server throw already
   surfaces through the existing `ActionResult` path onto the pre-send screen, which is
   what FIXES2.md asks for; a second copy of the rule in the browser is the duplication
   pass 2 removed.
4. **The rejection is a throw, not a `{ok:false}` return.** It matches how `sendList`
   already reports "List not found." and the pass-2 copy assertions, and the action
   wrappers turn it into `{ok:false, error}` unchanged.
5. **`sendTestEmail` untouched** — no partner value, so nothing to validate, and its
   missing post-render assertion stayed out of scope (it never became a one-liner in the
   same function).
6. **Out of scope, untouched as directed:** the surplus-closing-brace case,
   `runSendAction(listId, true, '')`'s no-id branch, the AI-generated subject
   preview-fidelity gap, the `SENDGRID_LIVE` `.trim().toLowerCase()` comparison,
   `lib/call.ts`, `docs/`, `packages/shared/src/database.types.ts`.

### Does the client message need any change?

**No** — as expected. Nothing Nick sees on the Templates page or the Send screen changed:
same chips, same preview, same Partner name box, same fallback wording ("your AT&T rep").
Item 1 only changes a failure path he reaches by typing braces into the Partner name box,
and it changes it from "every contact burns and the retry sends nothing" to a plain error
message with nothing sent. Item 2 is invisible to him entirely. The pass-1 message, with
the optional pass-2 addition if you want it, can go out as drafted.

### Deploy note for Zach (updated)

Unchanged, with one improvement: applying
`supabase/migrations/20260728000000_email_templates.sql` to the hosted project is now safe
to **interrupt** as well as re-run — no statement in it drops anything, so a hand-run that
dies partway can be re-run and cannot leave `email_templates` without its trigger or
without its RLS policy. Verified by applying it three times (including once over a
modified seed row) and by confirming the trigger/policy OIDs never change. Still
local-only; the app and the migration must ship together. Remember the tradeoff now
documented in the file header: a future change to that trigger or policy needs a new
migration file, not an edit to this one.
