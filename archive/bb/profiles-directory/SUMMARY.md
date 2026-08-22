# LYS-488 — Personal Profiles & Professional Contacts directory

Branch: `agent/bb-profiles-directory` · module: `apps/launch` · nothing outside
`apps/launch` was touched.

## What changed

### Database (authored only — NOT applied anywhere)

- **`apps/launch/supabase/platform-migrations/005_launch_people.sql`** (new) —
  creates `launch.people`: `id`, `full_name` (not null), `category` (not null,
  CHECK in `franchisee_gm` / `professional`), `relationship`, `email`,
  `cell_phone`, `notes`, `created_at` / `updated_at` + the house
  `launch.set_updated_at()` trigger. Plus an index on `(category, full_name)`
  (the directory's only read pattern), `COMMENT ON` for the table and for the
  `category` / `relationship` semantics, explicit grants for `authenticated` /
  `service_role`, `ENABLE ROW LEVEL SECURITY`, and — under a bannered POLICIES
  section in the same file — the standard pair: read for any provisioned
  platform user (`public.get_user_role() IS NOT NULL`), write for admin tier
  (`public.role_tier(...) >= public.role_tier('admin')`).
  It opens with a fail-fast `DO` block (like 002's) if the `launch` schema or
  `launch.set_updated_at()` is missing, and a second one for the spine RLS
  helpers.
- **`APPLY-ORDER.md`** — the apply table gains row 7 for `005`, marked
  🚧 AUTHORED, NOT YET APPLIED; the "APPLIED on 2026-07-29" banner now says
  explicitly that 005 is not part of that apply; the dependency rationale and a
  note on why 004 is skipped (a parallel unit holds it) are recorded, along with
  the rollback (`drop table launch.people;`).

**No hosted DDL was run.** No `supabase db push`, no `supabase link`, no
`apply_migration`. Applying 005 to `betterblend-platform` remains the human
checkpoint at review time, and must happen **before** the deploy that ships
`/profiles` — otherwise every `launch.people` endpoint 404s and the page 500s.

### App

- **`src/lib/people.ts`** (new) — hand-written `PersonRow` / `Person` /
  `PersonInput`, `rowToPerson` / `inputToColumns` / `personToInput`,
  `PERSON_CATEGORIES`, `CATEGORY_LABEL`, `RELATIONSHIP_SUGGESTIONS`,
  `byCategory`, a permissive `looksLikeEmail`. Same shape as `lib/launch.ts` —
  no ORM, no generated types.
- **`src/app/(app)/profiles/`** (new) — `page.tsx` (server, `force-dynamic`,
  metadata, one name-ordered single-table select, throws on error),
  `ProfilesClient.tsx`, `actions.ts` (`createPerson` / `updatePerson` /
  `deletePerson`, validating before the DB and revalidating `/profiles` and
  `/profiles/[id]`), `PersonForm.tsx` (create/edit modal shared by both pages),
  `loading.tsx`, and `[id]/` — `page.tsx`, `PersonDetailClient.tsx`,
  `not-found.tsx`.
- **`src/components/AppShell.tsx`** — a fourth `NAV` entry: "Personal Profiles",
  `/profiles`, glyph `☏`, prefix-aware `match`.
- **`README.md`** — data model is now six tables (with the "authored, not yet
  applied" caveat on `people`), the two new routes, and the new files in the
  structure tree.

The directory renders the two groupings as **two titled sections**, each with a
count chip, an inline "+ Add" that pre-selects that grouping, and its own empty
state. Sections beat Tabs here: with only two groupings, both empty states are
visible at once, and a user who doesn't know the app exists doesn't have to
discover a second tab. Styling is inline `React.CSSProperties` from
`src/lib/theme.ts`, `PageHeader`/`PageBody`, `useToast`, optimistic list state +
`useTransition` — no Tailwind, no CSS files, no new dependencies.

## Gate results

`./gates.sh` from the worktree repo root — **all green on the first run**, no
retry needed:

```
lint: pass
typecheck: pass
outreach-schema: pass
test: pass
```

(The worktree had no `node_modules`; `pnpm install --frozen-lockfile` was run
first. That is workspace setup, not a dependency change — the lockfile is
untouched.)

### Extra verification beyond the gates

Gates are lint + typecheck; they cannot see SQL. So `005` was applied to a
**throwaway local `postgres:16-alpine` docker container** (created and destroyed
in this session, never a hosted project, never the app's local database) on top
of the dry-run spine stub + `001` + `002`, and asserted:

- clean apply; **re-apply is a no-op** (idempotent)
- all 9 columns with the right types/nullability/defaults
- `relrowsecurity = true`; exactly 2 policies (`r` read, `*` all)
- the `people_set_updated_at` trigger present and actually bumping `updated_at`
  on UPDATE and not on INSERT
- grants: `authenticated` and `service_role` each hold SELECT/INSERT/UPDATE/DELETE
- the `category` CHECK rejecting an unknown value (`'vendor'` → `check_violation`)
- the fail-fast guard firing with its intended message on a database with no
  `launch` schema

## Data-model decisions I made beyond the spec

1. **`relationship` is free text with a `<datalist>`, not an enum or a CHECK.**
   The ticket says "at least contractor, signage company, equipment vendor" —
   read as a minimum vocabulary. The form offers Contractor / Signage Company /
   Equipment Vendor / Architect / Landlord for professionals and Franchisee /
   General Manager / Co-owner / Operating Partner for franchisee_gm, and accepts
   anything typed. A new kind of vendor therefore needs no migration. Free text
   → enum is a reversible tightening later; enum → free text is not.
2. **Added a `notes` column**, per the spec's DoD field list. It is nullable,
   free text, rendered `pre-wrap` on the detail page and not on the cards.
3. **Index on `(category, full_name)`, not on `category` alone** — the directory
   reads name-ordered within a grouping, and that is its only query.
4. **`rowToPerson` falls back to `professional`** for an unrecognised
   `category`. Unreachable through the CHECK today; a person filed under the
   wrong heading beats a directory that 500s if the constraint ever widens.
5. **Email validation is deliberately loose** (`/^[^\s@]+@[^\s@]+\.[^\s@]+$/`)
   and lives in the app, not the database. It catches a missing `@` without
   rejecting the real addresses a stricter pattern gets wrong. The column stays
   plain nullable text.
6. **One shared `PersonForm`**, used by both the directory's create modal and
   the detail page's edit modal — mirrors how `launch/components/LocationForm`
   is shared, so the two can't drift on fields or validation.
7. **The nav glyph is `☏`.** The existing set is monochrome geometric glyphs
   (`⌂ ◎ ☑`); `☏` reads as an address book and matches, where an emoji would not.
8. **Create adds to local state and stays on the directory**, rather than
   navigating to the new profile the way the checklists area does. Adding people
   is a batch activity; bouncing to a detail page after each one fights that.
9. **No search box.** Not in the DoD, and the diff is smaller without it. Worth
   adding once the directory outgrows one screen.

Explicitly NOT done, per spec: no location field or FK anywhere, no assignment
UI, no hover-cards on Store Summary (all LYS-489); no backfill of
`launch_locations.owner_name` / `co_owners` into `launch.people` — that text is
untouched and LYS-489 can decide whether those names become rows; no reference
to `public.profiles`; no cross-schema supabase-js embeds (every read here is a
single-table `launch` select).

## Codex cross-vendor audit — 2 findings, both fixed

Both were real. Fixed in a follow-up commit on the same branch.

### MAJOR — authorization: Server Actions had no role check

`createPerson` / `updatePerson` / `deletePerson` ran as the **service role**,
which bypasses RLS on every schema. So the "write = admin tier" policy in my own
`005_launch_people.sql` was unenforceable at the database, and **any signed-in
`launch` viewer could create, edit, or delete anyone in the directory.**
`(app)/layout.tsx` gates the *pages*, and only at `viewer` — and it is not a gate
a Server Action can lean on regardless: actions are POST endpoints addressable
directly, they never re-run a layout, and having rendered a page proves nothing
about what the caller may write.

**Fix:** a `denyIfNotAdmin()` helper at the top of all three mutations,
resolving the caller with `createServerClientFromCookies()` from
`@betterblend/auth/next` and returning `{ ok: false, error: "Admin access
required." }` when they don't hold `launch` admin tier. Two deliberate details:

- It uses **`requireRole(client, "launch", "admin")`** rather than
  `getUserRoles` + `roleSatisfies` applied by hand. `requireRole` is the auth
  package's own composition of exactly those two, and it is already the pattern
  `(app)/layout.tsx` uses — same contract, one call, nothing new to keep in sync.
- It **fails closed**: `getUserRoles` throws on a `user_roles` read error, so the
  resolve is wrapped and any failure to identify the caller is a refusal, not a
  pass.

It returns the error union rather than redirecting, as instructed — a redirect
from a Server Action throws `NEXT_REDIRECT` through the caller's `await`, past
the form's error handling, and the user gets a navigation instead of the message.
The existing UI already surfaces it: the form shows it inline, delete toasts it.

`launch/actions.ts` (locations) has the same gap and was **left untouched**, per
your instruction that it is out of scope and you'll flag it separately.

### MINOR — mailto header injection

`looksLikeEmail` accepted URI metacharacters and `PersonDetailClient`
interpolated the stored address raw into `href="mailto:…"`, so a saved value of
`owner@example.com?bcc=attacker@evil.test` rendered a live link silently BCCing a
stranger on whatever the user sent from it.

**Fix, at both ends** as instructed:

- `looksLikeEmail` now rejects `? & # %`, whitespace, and the quote/bracket/slash
  family before applying the shape check — so the value can't be stored.
- New `mailtoHref()` / `telHref()` helpers in `lib/people.ts` build the hrefs, so
  a row written before the check existed still can't inject. `%40` is folded back
  to `@` for a readable status bar.

One deviation worth your eye: **`telHref` does not `encodeURIComponent`.** It
whitelists to digits and `+`, which is strictly stronger than escaping and leaves
no metacharacter to escape. Encoding would turn `+` into `%2B`, and in a `tel:`
URI the `+` is the international dialling prefix and must survive literally —
so encoding would break every international number to defend against characters
the whitelist has already removed.

Verified by running the predicates over the injection strings directly, since the
repo has no test runner: all 6 injection variants (`?bcc=`, `&subject=`, `#frag`,
a `%3F`-encoded `?`, an attribute-breakout quote, an embedded space) rejected;
all 4 realistic addresses (`+` tagging, subdomains, multi-part TLD, `_`/`-`)
accepted; `tel:+44 20 7946 0100` → `tel:+442079460100` with the `+` intact.

`./gates.sh` re-run from the worktree root after both fixes: **all four green**
(lint, typecheck, outreach-schema, test).

### Follow-on this creates

Non-admins still SEE the write affordances ("+ New Profile", "+ Add", Edit,
Delete) and now get "Admin access required." on click. Gating the buttons needs a
`canWrite` flag threaded from the server, and doing it for profiles alone would
make it inconsistent with the rest of the app — every other Launch surface has
the same ungated buttons. Worth doing uniformly when you address
`launch/actions.ts`.

## Known follow-ons

- **Apply `005` at the checkpoint**, then confirm the `launch` schema is still
  in the platform project's PostgREST exposed schemas (it is, from LYS-422 — no
  new setting is needed for a new table in an already-exposed schema).
- The RLS pair carries 002's two known gaps unchanged: not org-scoped, and not
  keyed to `public.user_roles` (`tool = 'launch'`). Contact rows are ordinary
  internal directory data, so the same tier holds; tighten both together when
  002 is tightened. Note the app-level check added for the audit **is** keyed to
  `user_roles(tool='launch')` — so today the app enforces the sharper contract
  and the RLS policy is the looser backstop, not the other way round.
- The `/profiles` pages are unverified in a browser. Local rendering needs an
  `auth.users` + `public.profiles` + `user_roles(tool='launch')` fixture that
  this environment does not have (documented in `apps/launch/README.md`), and
  the table does not exist on any project yet. Read/write paths are typechecked
  and the SQL is proven; the pixels are not.

## Draft: share-with-client message

> Hi Corbin — the Personal Profiles directory is built and ready for review.
>
> There's a new **Personal Profiles** section in the Launch tool with two
> groups: **Franchisees & General Managers** and **Professional Contacts** (your
> contractors, signage companies, equipment vendors, and anyone else outside the
> business you work with). Each person has a name, their role or relationship to
> Better Blend, an email, and a cell phone — plus a notes field for anything
> else worth remembering. You can add, edit, and remove people, and email
> addresses and phone numbers are click-to-contact on a person's page.
>
> Two things worth flagging:
>
> - The relationship field is open — we've pre-loaded the common ones as
>   suggestions, but you can type anything. If a new kind of vendor comes along
>   you just type it; nothing needs to be changed on our end.
> - Profiles aren't tied to specific stores yet. That's the next piece of work
>   (assigning people to locations, and seeing them on the store pages) and it's
>   already queued up as its own item.
>
> Once you've had a look, let me know if the two groupings match how you
> actually think about these people, or if there's a third group we're missing.

## Stopped at the branch

No merge, no push, no deploy, no hosted DDL. Work is committed to
`agent/bb-profiles-directory`.
