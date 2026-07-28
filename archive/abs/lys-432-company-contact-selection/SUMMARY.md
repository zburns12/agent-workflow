# Summary — LYS-432: company-level contact selection

Insert a company-level contact-selection step between enrichment and send: a company
that fans out into many enriched contact rows now produces **one primary recipient per
company by default**, with runner-ups kept as visible, swappable alternates. Deterministic
title-tier ranking picks the primary; a single Claude **Haiku** call breaks only genuinely
ambiguous companies. The send flow targets primaries + explicitly opted-in alternates;
every other grouped row becomes `send_status='skipped_alternate'`.

## What changed

**Migration (additive)** — `supabase/migrations/20260722120000_company_contact_selection.sql`
- Adds to `contacts`: `company_key text`, `is_primary boolean not null default false`,
  `opted_in boolean not null default false`, `selection_rank int`, `selection_reason text`
  (CHECK: the 8 spec reasons, or NULL). Index `contacts_company_key_idx (list_id, company_key)`.
- Drops + recreates `contacts_send_status_check` to add `'skipped_alternate'` — purely
  additive (no existing value removed, so every current row stays valid). All new columns
  nullable/defaulted → existing data untouched.

**Types** — regenerated `packages/shared/src/database.types.ts` via `npm run db:types`
(local Supabase). Added `SelectionReason` union, extended `SendStatus` with
`'skipped_alternate'`, and added the five selection columns to `Contact` in
`packages/shared/src/index.ts`.

**Selection logic** — new `apps/web/lib/selection.ts` (server-only, service-role client):
- `companyKeyOf`: lowercased email **domain** is authoritative; generic/free domains
  (gmail, yahoo, outlook, …) never group (each stands alone); no email → normalized
  company name (+zip from the `enrichment` jsonb when present).
- Deterministic tiers: 1 owner/CEO/president/principal/founder/GM · 2 director/VP/head-of
  · 3 other titled · 4 named/no-title · 5 generic inbox (only primary when no named person).
  Within a tier: prefer a contact with a phone, then first-found (`created_at`, `id`).
- AI tie-break: only when ≥2 named, titled people tie at the top tier (1–3) **and**
  `hasAnthropicKey()` — one `callClaude` with `HAIKU` (`claude-haiku-4-5-20251001`) picks
  the likeliest telecom decision-maker (`selection_reason='ai_pick'`). No key / HTTP error
  → deterministic first-in-top-tier, never a failure. Deterministically-resolved companies
  never call AI.
- `computeSelection` (re-runnable) preserves `opted_in` and any `manual_override` primary
  across recompute. `setPrimary` / `setOptedIn` / `resetCompanyOverride` back the UI
  overrides. `ensureSelection` computes only when a list has no `company_key` yet (cheap
  no-op afterward), called from read + preview + send paths.
- Added `HAIKU` const to `apps/web/lib/ai.ts` (reuses the existing `callClaude`; no SDK dep).

**Send integration** — `apps/web/lib/send.ts`
- `buildSendPreview` + `sendList` call `ensureSelection`, target only `is_primary || opted_in`,
  and mark every other pending grouped row `'skipped_alternate'` (batched) instead of emailing.
- `SendPreview` gained `companies` (distinct recipient company_keys) and `alternates`.
- Live-send gates (`liveAvailable`, `liveAllowedForList`, `resolveSendMode`) untouched.

**UI** — `apps/web/app/lists/[id]/ListDetail.tsx` (+ `page.tsx` passing selection fields,
+ new `selectionActions.ts`)
- List view groups by company: primary row shows a selection-reason chip and `+N alts`
  count; the expand panel lists Primary + alternates with **Make primary** / **Add to send**
  (opt-in) buttons, and **Reset to auto** when a company is manually overridden.
- Header + "All companies" stat now read companies (with contact count); a **Recompute**
  button re-runs selection (manual picks stay sticky).
- Send modal reads **"X companies / Y recipients"** with an "N alternates held back" note.

## Gate results (`./gates.sh` from repo root)

- lint: **pass**
- typecheck: **pass** (both `apps/web` and `packages/enrichment` tsconfigs)
- tests: none configured in this repo

(One-time setup: this worktree had no `node_modules`; ran `npm install` — no dependency
changes, just install. A stale `.next/types` entry for the removed test route briefly failed
typecheck; cleared `.next` and re-ran green.)

## Verification (end-to-end, local Supabase, simulate mode — no real mail)

Seeded a synthetic list and drove it through the real app paths (page render, and a
throwaway route calling `buildSendPreview`/`sendList`, since removed):

- A company with **12 contacts on one domain → exactly 1 primary** (CEO, `tier_1_title`);
  correct tier ordering; phone-preference broke a tier-2 tie (IT Director w/ phone over VP
  w/o); generic inboxes ranked last as alternates.
- **Name variants collapsed**: `Bob's Plumbing, Inc.` + `Bobs Plumbing LLC` → one company,
  one primary (fixed the normalizer to drop apostrophes so `bob's` == `bobs`).
- Two `gmail.com` rows stayed **standalone** (generic domains never group).
- A lone generic inbox → primary with `generic_fallback`.
- **Manual override is sticky**: making an alternate the primary survived a full recompute;
  an `opted_in` alternate was preserved too.
- Send: preview read **"4 companies / 5 recipients"** (Sue as manual primary + opted-in
  Bob Roe both in Acme = 1 company / 2 recipients — proves the distinction); **11 alternates
  → `skipped_alternate`**; 5 sent in `simulate` mode; live gates never engaged.

## Assumptions / conservative calls beyond the spec

1. **AI ambiguity = ≥2 named contacts tied in the top titled tier (1–3).** Tier-4 ties
   (named, no title — no seniority signal to reason about) resolve deterministically
   (phone → first-found) with **no** Haiku call, to keep AI cost strictly on cases where a
   title actually informs the pick.
2. **Zip fallback** reads `zip`/`postal_code`/`zipcode` or a 5-digit run in the enrichment
   `location` string; when absent, normalized company name alone is the key (spec-permitted).
3. **A sole generic inbox** for a company is labeled `generic_fallback` (more informative)
   rather than `only_contact`.
4. **`ensureSelection` runs on the list-detail read path** so the UI always has grouping;
   it's a no-op once `company_key` is populated, and AI only fires on first computation of
   an ambiguous company.
5. **`selection_rank`** is assigned 1=primary then runner-ups in ranked order (a display aid;
   not otherwise load-bearing).

## Notes for the reviewer

- The `contacts.send_status` CHECK change is the only constrained-path touch; it is strictly
  additive (adds `skipped_alternate`), verified against the live local constraint.
- No new dependencies. No enrichment write-path or SendGrid webhook/gate changes.
- Next.js caches `fetch` (which supabase-js uses); the demo relies on `revalidatePath` after
  mutations, which the new selection actions already call — no change to that contract.

## Drafted client message (Nick)

> Quick update on the send flow: when a company comes back from enrichment with a bunch of
> contacts, we now automatically pick **one** person to email — ranked by seniority (owner /
> exec first, then director/VP, and so on), and for the genuinely close calls a quick AI pass
> chooses the best decision-maker for a connectivity pitch. Everyone else on that company is
> kept right there as an "alternate" — you can swap who's primary, or add a second person to
> the send for a big account, in one click. The pre-send screen now tells you "X companies /
> Y recipients" so you always know exactly how many companies you're touching, not just how
> many rows. Default is one email per company; nobody gets double-emailed unless you opt them
> in. Want to confirm that default on Thursday's call.

## Status

STOPPED at the branch — no merge, push, or deploy. Migration applied to the local Supabase
only; it will apply to the shared/hosted project on the next `supabase db push` / deploy.
