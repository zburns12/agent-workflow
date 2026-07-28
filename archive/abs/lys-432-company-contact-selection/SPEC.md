# Spec: ABS / lys-432-company-contact-selection

- Linear issue: https://linear.app/lysten/issue/LYS-432
- Repo: ~/code/abs/enrichmentPipeline · module: repo root · tier: A
- Routing: clarity=med blast=high failure-cost=high → T3
- Branch: agent/abs-lys-432-company-contact-selection (based on main @ 2b32565, includes LYS-404 + LYS-405)

## Task

Insert a **company-level contact-selection step between enrichment and send** so a
company that fans out into many enriched contact rows produces **one primary
recipient per company by default** (Nick can override / opt-in extras). Deterministic
title-tier ranking picks the primary; a single Claude Haiku call breaks only genuinely
ambiguous companies. Runner-ups are stored as alternates (visible, swappable, never
auto-sent). The send flow targets primaries + explicitly opted-in alternates; every
other grouped row becomes `send_status='skipped_alternate'`. The list UI groups by
company and pre-send counts read "X companies / Y recipients." Full behavior,
tiers, and acceptance are in the Linear issue — build to that spec.

## Definition of done

**Data model (migration)**
- [ ] Additive columns on `contacts`: `company_key text`, `is_primary boolean not null
      default false`, `opted_in boolean not null default false` (manual alternate
      opt-in), `selection_rank int`, `selection_reason text` (CHECK in
      `'tier_1_title'|'tier_2_title'|'tier_3_title'|'tier_4_named'|'ai_pick'|'only_contact'|'generic_fallback'|'manual_override'`).
- [ ] Extend the `contacts.send_status` CHECK to add `'skipped_alternate'` (drop +
      recreate the constraint — this is a constraint migration, do it carefully and
      leave existing rows valid). All columns nullable/defaulted so existing data is untouched.
- [ ] Regenerate `packages/shared/src/database.types.ts` via `npm run db:types` and
      add the corresponding types to `packages/shared/src/index.ts`.

**Selection logic** (new `apps/web/lib/selection.ts`)
- [ ] **Grouping:** `company_key` = lowercased email domain (authoritative). Generic/free
      domains (gmail, yahoo, outlook, hotmail, aol, icloud, gmx, proton, …) NEVER group —
      those rows stand alone. No email → fallback to normalized company name (+ zip if
      present in the `enrichment` jsonb, else normalized name alone). Collapses
      name-variant duplicates of the same company.
- [ ] **Deterministic ranking** within a company: Tier 1 owner/CEO/president/principal/
      founder/GM; Tier 2 director/VP/head-of; Tier 3 other titled person; Tier 4 named,
      no title; Tier 5 generic inbox (info@/sales@/contact@/office@) — eligible ONLY when
      no named person exists. Within a tier prefer a contact that also has a phone; tie-break
      first-found (stable, e.g. by `created_at`,`id`). Set `is_primary`, `selection_rank`,
      `selection_reason` accordingly.
- [ ] **AI tie-break (ambiguous only):** when the deterministic pass has no clear winner
      (e.g. several named people tied at the top tier), ONE `callClaude` with the Haiku
      model (`claude-haiku-4-5-20251001`) picks the likeliest decision-maker for a
      telecom/connectivity pitch; `selection_reason='ai_pick'`. Do NOT call AI on companies
      the deterministic pass resolves. Gate on `hasAnthropicKey()` — if no key, fall back to
      deterministic first-in-top-tier, never fail.
- [ ] Selection is a re-runnable server action; recomputing must NOT clobber a
      `manual_override` — manual picks are sticky across recompute unless explicitly reset.

**Send integration**
- [ ] Send targeting (`buildSendPreview`/`sendList` in `lib/send.ts`) targets only
      `is_primary OR opted_in`; other grouped rows get `send_status='skipped_alternate'`
      rather than being emailed. Compute selection if missing before preview/send.
- [ ] Pre-send summary shows "X companies / Y recipients" (not raw row counts).
- [ ] Do NOT touch or loosen the live-send gates (`SENDGRID_LIVE`, `liveAllowedForList`).

**UI** (`ListDetail.tsx`)
- [ ] List view groups by company: primary (name, title, email), alternate count, and an
      override affordance — swap primary, or opt an alternate into the send. Override sets
      `selection_reason='manual_override'`.

**Gate / hygiene**
- [ ] `./gates.sh` passes (from repo root). `.agent/SUMMARY.md` written (what changed,
      gate results, every assumption beyond this spec, drafted client message).
- [ ] STOP at the branch — no merge, push, or deploy.

## Constraints

- Complete in a single pass; do not ask questions — make the conservative call and record it.
- Follow AGENTS.md. Minimal diff beyond the feature.
- The `send_status` CHECK change touches a constrained data-migration path — keep it additive
  in effect (only adds an allowed value), never invalidate existing rows.
- AI cost control is explicit: Haiku runs ONLY on ambiguous companies. Reuse the existing
  Anthropic client; do not add an SDK dependency.
- Do NOT modify the enrichment package's write path or the SendGrid webhook/gate code.
- If gates fail: fix from output, retry ONCE, else stop and write the remaining failure to SUMMARY.

## Canonical examples

- `apps/web/lib/send.ts` (`sendList`, `buildSendPreview` target selection + `email_sends`)
  — where to add primary/opted-in targeting and `skipped_alternate`.
- `apps/web/lib/ai.ts` (`callClaude`, `SONNET`, `hasAnthropicKey`) — add a `HAIKU`
  const (`claude-haiku-4-5-20251001`, matching `packages/enrichment/src/ai.ts`) and reuse
  `callClaude` for the tie-break.
- `apps/web/lib/lists.ts` (`getListDetail`) — the read to regroup by company.
- `apps/web/app/lists/[id]/ListDetail.tsx` — grouping UI + override + pre-send counts.
- `supabase/migrations/20260624000000_init.sql` (contacts table + `send_status` CHECK) and
  `20260722000000_enrichment_jobs.sql` (additive migration + index + RLS style).

## Assumptions (made by the spec-writer — review these first)

1. **Selection lives in the web app** (`lib/selection.ts`) as a re-runnable server action,
   not in the enrichment package — because send + Nick's overrides live in the web app and
   enrichment should stay stable. Persists to `contacts` columns.
2. **`contacts` columns over a new `companies` table** — simpler given the current schema;
   grouping is derived via `company_key`. (Worker may choose a companies table if clearly
   cleaner; default is columns.)
3. **`company_key` = email domain**, generic domains never group; no-email fallback =
   normalized company name (+ zip from `enrichment` jsonb if available, else name only).
   If zip isn't reliably present, normalized name alone is acceptable.
4. **Manual overrides are sticky** across selection recompute (only reset on explicit user reset).
5. **Selection is computed on demand** (auto if missing at preview/send time, plus a manual
   recompute affordance), rather than wired into the enrichment worker run.
6. **Haiku fallback:** no Anthropic key → deterministic first-in-top-tier, never a hard failure.
