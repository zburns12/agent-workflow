# Spec: ABS / template-library

- Linear issue: https://linear.app/lysten/issue/LYS-433/feattemplates-template-library-page-nick-managed-email-scripts-with
- Repo: `~/code/abs/enrichmentPipeline` · module: repo root (change surface is `apps/web` + `supabase/`) · tier: **A**
- Routing: clarity=high blast=high failure-cost=high → **T3** (+ cross-vendor audit at verify)
- Branch: `agent/abs-template-library`

## Task

Nick's email scripts are currently a hardcoded `TEMPLATES` array in
`apps/web/lib/send.ts:29` — three AT&T/ABS templates he cannot edit without a
developer, and a literal `[AT&T Rep]` bracket he hand-edits per send for partner
personalization. Move that copy into the database and give him a Templates page
he owns: list, create, edit, duplicate, archive, and preview templates with
clickable merge-field chips. The pre-send confirmation screen keeps its existing
template dropdown but sources it from the database instead of the constant, adds
a per-send **Partner name** input that fills the new `{{partner_name}}` merge
field (retiring the manual `[AT&T Rep]` edit), and records which template each
send used on `email_sends.template_id` so the later analytics work (LYS-435) can
answer "which template gets opens". Editing a template must not change the
recorded history of past sends — the existing send-time `subject` /
`body_preview` snapshot on `email_sends` already covers that and stays.

There is no attached client artifact on this issue; the issue description is
itself the spec source, and the existing hardcoded templates in
`apps/web/lib/send.ts` are the canonical copy to migrate.

## Definition of done

- [ ] Migration `supabase/migrations/20260728000000_email_templates.sql`, **additive
      only**: creates `public.email_templates` (`id uuid pk default gen_random_uuid()`,
      `name text not null`, `subject text not null`, `body text not null`,
      `tag text`, `archived boolean not null default false`,
      `created_at`/`updated_at timestamptz not null default now()`), enables RLS
      with the same permissive-authenticated policy shape the other tables use in
      `supabase/migrations/20260624000000_init.sql`, and adds
      `email_sends.template_id uuid null references public.email_templates(id)`
      (nullable, `on delete set null`) plus an index.
- [ ] The same migration **seeds the three existing templates** (`partner-intro`,
      `att-pricing`, `internet-air`) verbatim from `apps/web/lib/send.ts` using
      **fixed literal UUIDs** so local and prod agree, with `[AT&T Rep]` in the
      partner-intro body replaced by `{{partner_name}}`.
- [ ] `apps/web/lib/templates.ts`: data layer (`listTemplates`, `getTemplate`,
      `createTemplate`, `updateTemplate`, `duplicateTemplate`,
      `setTemplateArchived`) mirroring the shape of `apps/web/lib/reps.ts`.
- [ ] New `/templates` page (`apps/web/app/templates/{page.tsx,actions.ts,TemplateLibrary.tsx}`)
      added to the top nav in `apps/web/app/_components/Nav.tsx`, with: list view
      (name, subject, tag, last edited), create/edit form (name, subject, body,
      free-form tag), clickable merge-field chips that insert at the cursor,
      a live preview pane rendered with sample data, duplicate, and archive.
- [ ] Archived templates are hidden from both send selectors but still readable
      for history.
- [ ] Merge fields render correctly in preview **and** in real sends:
      `{{contact_name}}`, `{{company_name}}`, `{{rep_name}}`, `{{partner_name}}`,
      and the pre-existing `{{first_name}}` / `{{last_name}}` keep working.
- [ ] A **Partner name** text input on the pre-send confirmation screen (both the
      initial-send and follow-up panels in `apps/web/app/lists/[id]/ListDetail.tsx`)
      feeds `{{partner_name}}` through `runSendAction` / `runFollowUpSendAction`
      into `sendList` / `sendFollowUp`.
- [ ] All four `email_sends` insert sites in `apps/web/lib/send.ts` (~lines 368,
      377, 486, 494 — sent and failed paths of both send functions) record
      `template_id`; AI-generated / custom emails record `null`.
- [ ] Send-time `subject` / `body_preview` snapshotting is unchanged, so editing
      a template does not alter past send history.
- [ ] `./gates.sh` passes in the worktree (run from repo root).
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, assumptions
      encountered beyond this spec, **and a drafted share-with-client message**
      for Nick describing the new Templates page in his terms.
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy, and
      do NOT apply the migration to the hosted Supabase project.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the
  conservative judgment call and record it in `.agent/SUMMARY.md`.
- Follow AGENTS.md. Minimal diff: touch nothing unrelated to the task.
- **Migrations are manual in this repo (no CI).** Apply the new migration to your
  LOCAL Supabase only (`supabase start` / `supabase db reset`). Never
  `supabase db push`, never target the hosted project. Zach applies it at deploy.
- **Additive DDL only.** No `drop`, no `truncate`, no destructive rewrite of
  existing rows. Existing `email_sends` rows must stay valid with a null
  `template_id`.
- **Do NOT loosen the SendGrid live-send gate.** You are editing `send.ts`, which
  contains it: live delivery requires `SENDGRID_LIVE === "true"` AND the UI
  "Deliver for real" checkbox. Treat it as load-bearing; never bypass it to make
  a test pass. Verify by inspection that your diff leaves the gate intact.
- Do NOT import `createServiceClient()` into a Client Component or expose it to
  the browser — templates CRUD goes through server actions, like `reps/actions.ts`.
- Do NOT commit anything under `**/data/`, `**/intake/`, `**/output/`, or
  generated `**/ui/mockup.html` / `**/ui/*.png` (real client PII, gitignored).
- Do NOT add new dependencies (no rich-text editor, no form library) — plain
  textarea + the repo's existing inline-style approach. If you believe one is
  unavoidable, stop and say so in `.agent/SUMMARY.md` instead of adding it.
- Preserve the existing `templateId === 'generated'` sentinel path in
  `ListDetail.tsx:206` that routes AI-generated copy around template selection.
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop
  and write what you tried and the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `apps/web/lib/reps.ts` + `apps/web/app/reps/{page.tsx,actions.ts,RepsDirectory.tsx}`
  — the exact CRUD shape to imitate: `force-dynamic` server page → typed lib
  functions → `'use server'` actions returning `ActionResult<T>` with
  `revalidatePath`, client component for interaction.
- `supabase/migrations/20260724000000_intake_review_gate.sql` — house migration
  style: additive-only, heavily commented, `add column if not exists`, explicit
  note that nothing destructive happens.
- `supabase/migrations/20260624000000_init.sql:79-104` — `email_sends` DDL and the
  RLS enable/policy pattern the new table must follow.
- `apps/web/lib/send.ts:126-139` — `getTemplate` / `render` / `nameParts`; the
  `render()` regex (`{{(\w+)}}`) is what makes merge fields work, keep it.
- `apps/web/app/lists/[id]/ListDetail.tsx:625-650` and `:795-815` — the two
  existing template-dropdown blocks on the pre-send screens to extend.

## Assumptions (made by the spec-writer — review these first)

1. **Template identity changes from slug to UUID.** Existing code keys templates
   by string slug (`'partner-intro'`); the table uses UUID pks. Chose to seed the
   three templates with **fixed literal UUIDs** in the migration rather than add
   a parallel `slug` column — one identity concept, and fixed literals keep local
   and prod byte-identical. Reversible; nothing else references the old slugs.
2. **`[AT&T Rep]` becomes `{{partner_name}}` in the seeded partner-intro copy.**
   The issue says `{{partner_name}}` exists to replace Nick's manual partner
   editing, and that bracket is the only thing he was editing. Chose to convert it
   in the seed so the feature works on day one without Nick re-authoring.
3. **"Defaulting to last-used" resolved as most-recent globally.** The app has no
   auth/per-user identity, and campaign selection (the issue's other suggested
   default) does not exist yet. Chose: default the dropdown to the template on the
   most recent `email_sends` row with a non-null `template_id`, falling back to the
   first non-archived template. Cheap to change when campaigns land (LYS-434).
4. **Campaign-type tag is a free-form text field, no enum, no validation.** The
   issue explicitly says free-form "matching whatever buckets Nick/Britt define",
   and those buckets aren't defined until Thursday. No tag-based auto-selection is
   built — the issue gates that on campaign selection existing.
5. **`{{contact_name}}` is added to the render vars as the full contact name.** The
   issue lists it as a chip but `send.ts` currently only builds
   `first_name`/`last_name` via `nameParts()`. Added alongside, not replacing —
   the seeded templates use `{{first_name}}` and must keep rendering.
6. **Preview pane uses static sample data**, not a real list row (sample:
   contact "Jane Smith" / company "Acme Manufacturing" / rep = first active rep /
   partner "Your AT&T Rep"). The pre-send screen already previews against real
   recipients; making the Templates page reach into list data is scope the issue
   didn't ask for.
7. **Archive is `archived boolean`, not a timestamp.** The issue names the field
   "archived"; boolean matches the `active` flag already used on `reps`.
8. **`template_id` is nullable with `on delete set null`.** Historical rows have no
   template, and AI-generated/custom sends legitimately have none. Never block a
   send on template bookkeeping.
9. **Follow-up sends get the same treatment as initial sends.** The issue says
   "the pre-send confirmation screen" (singular) but `sendFollowUp` is a second
   real send path with its own template dropdown; leaving it on the old constant
   would half-ship the feature and silently drop `template_id` on follow-ups.
10. **No versioning, no per-step sequence templates, no A/B assignment** — all
    three are explicitly out of scope per the issue (LYS-434 / analytics phase).

## Routing rationale

- **Clarity: high.** The issue is unusually well specified and the canonical copy
  to migrate already exists in the repo.
- **Blast radius: high.** Tier-A client app, a Supabase migration, and the live
  email send path — three of AGENTS.md's "forces full review" paths at once.
- **Failure cost: high.** Gates cannot catch the failure modes that matter here:
  a wrong `render()` change emails malformed copy to real prospects, and a
  careless edit in `send.ts` could weaken the live-send gate. Both pass lint and
  typecheck.

→ **T3** (Opus via Claude Code), with a cross-vendor audit at VERIFY focused on
the send path and the migration.

Decomposition was considered — (1) migration + data layer, (2) Templates page,
(3) send-flow integration — but (2) and (3) both consume the migration and the
new `lib/templates.ts`, so three worktrees would serialize on a shared
foundation and conflict for modest parallelism gain. Dispatching as one T3 pass.
