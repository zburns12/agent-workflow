# LYS-412 — Outreach platform auth adapter + org/location scoping

**Branch:** `agent/betterblend-outreach-auth-adapter` (5 commits, base `88e4860`)
**Status:** complete — root `./gates.sh` green. Not pushed, not merged.

```
5d048d4 fix(LYS-412): stop the middleware matcher skipping any path containing .svg
1ab0999 fix(LYS-412): org-wide callers keep every location when homed at a store
3dfb276 fix(LYS-412): log scope-resolution failures instead of returning detail
f181895 fix(LYS-412): harden the scope guard after review
1047f60 feat(LYS-412): replace NextAuth with the platform session + org/location scoping
```

---

## What changed

### 1. NextAuth is gone

Deleted: `lib/auth.ts` (incl. the Credentials bypass and every session callback),
`app/api/auth/[...nextauth]/`, `app/login/`, `components/LoginForm.tsx`,
`components/TenantProvider.tsx` + `components/Providers.tsx` (the
`Tenant.brandColor` theming surface), `types/next-auth.d.ts`, `lib/admin-auth.ts`,
`lib/tenant-context.ts`, and — per spec assumption 5 — `app/api/tenant/` and
`app/api/admin/tenants/`.

`next-auth` and `@auth/prisma-adapter` are out of `package.json`; **no `next-auth`
import remains anywhere in `apps/outreach`** (verified by grep). `app/layout.tsx`
no longer wraps children in `Providers`, and `app/not-authorized/page.tsx` links
to the shell instead of calling `signOut`.

### 2. The platform session

- `@betterblend/auth` added as `workspace:*`; `transpilePackages` set in
  `next.config.js` (the package ships TS source).
- `middleware.ts` uses `refreshPlatformSession` and bounces to the shell login,
  copying `apps/launch/src/middleware.ts`. **One addition:** `/api/cron` and
  `/api/unsubscribe` stay public — cron authorizes with `CRON_SECRET` and
  unsubscribe with an HMAC token, and gating them on a session would break both.
  **One deviation:** the matcher drops Launch's `.svg` exclusion — see fix 2.
- `"outreach"` added to `TOOLS` in `packages/auth/src/roles.ts`, with the matching
  `TOOL_META` entry in `apps/shell/app/page.tsx`, plus `NEXT_PUBLIC_OUTREACH_URL`
  in `turbo.json` `globalEnv` and root `.env.example` (AGENTS.md steps 1–4).
- `npm run dev` moved to **port 3003** — shell owns 3000, and the two must run
  together for local login to work.

### 3. `requireAuthAndScope` — the IDOR guard

`lib/api-auth.ts`. Returns `{ userId, organizationId, locationId, role, orgWide }`
or a `NextResponse`, keeping `isAuthError` so the call-site shape is unchanged for
LYS-413. Order of operations, which is the security property:

1. Supabase user from request cookies; none → **401**.
2. `public.profiles` by `id = user.id`; no row → **403**; `disabled_at` set → **403**.
3. Unrecognised `profiles.role` or empty `organization_id` → **403**.
4. Per-tool gate `requireRole(supabase, "outreach", "viewer")` → **403**.
5. `organizationId` from the profile — **never** from cookie, header, query or body.
6. Location: staff get their own and nothing they ask for. Org-wide callers get
   **every** location (`null`) unless they explicitly narrow, and then only after
   `locationBelongsToOrg` proves it. A foreign or stale id resolves to **`null`,
   never to itself** — never to the caller's own home store either (fix 1).

**Invariant for callers:** `locationId === null` means "no single-location filter"
and is only ever returned when `orgWide` is true, so a null can never widen a
single-location caller. Callers must still filter every query by `organizationId`.

Two refusals worth naming, both chosen in the deny direction:

- A **staff profile with no `location_id` is refused**, not given `locationId: null`.
  `profiles.location_id` is nullable; returning null would hand the least
  privileged role an unfiltered read of the whole organization.
- A **location lookup that errors refuses (500)** rather than reporting "not
  yours". For staff that would be harmless, but for an org-wide caller it
  resolves to an unfiltered scope, so a database blip would silently widen the
  request instead of narrowing it.

`requireAdmin` → `requireOrgWideAccess(request)`: same context, refused unless
`profiles.role ∈ ('super_admin','admin','owner')`.

`lib/location-context.ts` replaces `lib/tenant-context.ts` — the same cookie
mechanism, renamed `active-location-id`, documented as untrusted.

### 4. Prisma

`prisma/migrations/20260806173000_drop_nextauth_identity/` drops `User`,
`Account`, `Session`, `VerificationToken`, `outreach.profiles` (incl. `tenantId`,
`@@unique([userId, tenantId])`, `@@index([tenantId])`) and `enum ProfileRole`.
Generated with the schema-to-schema diff from `prisma/README.md`; **Prisma never
introspected a database, so P4002 never arose and nothing was added to the
datasource's `schemas`.** The schema now documents that Outreach has no identity
models at all.

### 5. Local dev identity

`apps/outreach/supabase/` — own local instance (ports 54521/54522, offset from
Launch's) with `local/README.md`, and scripts wired as
`db:start` / `db:local` / `db:verify` / `db:stop`:

- `00_platform_spine_local.sql` — the `public` spine as a local fixture, **with
  the spine RLS policies**. Those are load-bearing here, not defence in depth:
  the guard reads `profiles`/`locations` with the anon key as the signed-in user,
  so without them every request 403s.
- `01_dev_identity.sql` — `auth.users` + `auth.identities` + `public.profiles` +
  `public.user_roles` for three users: `dev-admin@betterblend.local` (org-wide,
  unhomed), `dev-owner@betterblend.local` (org-wide, homed at Clifton — added by
  fix 1 below) and `dev-staff@betterblend.local` (staff, Mason). Password
  `devpassword`.
- `verify_dev_login.mts` — signs in against local GoTrue and runs the real
  `resolveScope` against the real database under real RLS.

**No credentials bypass and no dev branch in the auth path.** The local instance
is a separate GoTrue using email+password; nothing in `lib/api-auth.ts` or
`middleware.ts` knows which provider minted the session.

---

## Gate results

| Gate | Result |
|---|---|
| **root `./gates.sh`** — lint | **pass** |
| **root `./gates.sh`** — typecheck | **pass** |
| **root `./gates.sh`** — outreach-schema | **pass** |
| **root `./gates.sh`** — test | not configured (skipped) |
| `apps/outreach/gates.sh` — lint | pass |
| `apps/outreach/gates.sh` — typecheck | **FAIL — expected, see handoff** |
| `apps/outreach/gates.sh` — test | pass (vitest, 308 tests across 30 files) |

No retry was needed; the root gates were green on the first run and stayed green.

### Verified locally (there is no CI, and preview auth cannot be logged into)

- **Migration from scratch.** Bare Postgres 15 + `prisma/spine-fixture.sql` +
  all three migrations applied clean; `prisma migrate status` → "Database schema
  is up to date!"; `prisma generate` and `prisma/seed.ts` both run. Confirmed
  `outreach.profiles` is gone and `public.{organizations,locations,profiles,user_roles}`
  are intact — the two `profiles` tables are the confusion this migration had to
  avoid.
- **29 unit tests** in `tests/lib/api-auth.test.ts` covering the four issue
  criteria plus every refusal, and **14** in `tests/middleware.test.ts` over the
  matcher (308 pass across the whole vitest suite). The Supabase client is faked structurally rather
  than per-call, so a guard that dropped the `organization_id` filter would pass
  a call-count mock and fails these.
- **`db:verify` end to end** — all three dev users signed in against local GoTrue, real
  `resolveScope`, real database, real RLS: all **16** checks pass, including
  cross-location denial, org-wide reads, foreign-location → null, 401/403 refusals.
- `lib/rateLimit.ts` is **byte-identical** to `88e4860` (`git diff` empty).

### `apps/outreach/review.sh`

Run twice over the commits (`--security --spec`); reports are in `docs/reviews/`.

- Run 1 (over `1047f60`): 2 Critical, 2 Major → fixes in `f181895`.
- Run 2 (over both commits): 1 Critical, 3 Major. One of those — error messages
  leaking internal detail — I accepted and fixed in `3dfb276`. The rest I judged
  invalid; reasons below.

**The review gate did not reach 0 Critical / 0 Major.** It reports 1 Critical and
2 Major that I am declining rather than 3 findings I fixed; `3dfb276` was not
re-reviewed (the spec allows one fix cycle). Zach should overrule me on any of
these he disagrees with.

Acted on, across `f181895` and `3dfb276`:

- added UUID-shape validation before the location query (malformed → "no
  location", no round-trip);
- split the location check into yes/no/error so an errored lookup refuses;
- validate `profiles.role` against the known enum, refusing an unrecognised value;
- 500 bodies made generic, detail sent to `createLogger('api-auth')`.

Declined, with reasons:

| Finding | Why not |
|---|---|
| CRITICAL "missing type safety" on the `ProfileRow` cast | Its proposed fix is verbatim the existing line. The underlying concern is now handled by validating `role` and `organization_id` at runtime. |
| CRITICAL "missing CSRF protection — set `sameSite: 'strict'`" | The cookie's value is validated against the caller's own organization before use, so forcing it on a victim can at most show them one of *their own* locations. `'strict'` would break the preference on ordinary navigation in from the shell. Rationale is now in the file. |
| MAJOR "hardcoded UUIDs / instance id" in `01_dev_identity.sql` | The only fixed UUID is `auth.users.instance_id`, GoTrue's required single-tenant value; user ids already use `gen_random_uuid()`. Annotated. |
| MAJOR "`secure` flag only in production" | `secure: true` on `http://localhost` silently drops the cookie and breaks local dev. Behaviour is unchanged from before this ticket. |
| MINOR "relies solely on RLS for the location check" / "hardcoded cookie name" | Both were already false — the explicit `.eq('organization_id', …)` filter and the module-level `COOKIE_NAME` constant were there from the first commit. |

The four declined items above are the 1 Critical + 2 Major the gate still reports
(the third Major, error-message exposure, was fixed). They repeated verbatim
between runs, including the two that were already false on the first commit — so
a third cycle would not have moved the number.

---

## Fix 1 — org-wide callers homed at a store (post-verification)

Verification found one real defect, in `resolveScope`'s org-wide branch.

**The defect.** An org-wide caller's resolved location started from
`profile.location_id`:

```ts
let locationId: string | null = profile.location_id;   // wrong
```

So an org-wide user who *also* has a home store came back with
`locationId = <their store>` while `orgWide === true`. Any route filtering by a
non-null `locationId` then showed them only their home store — **including routes
behind `requireOrgWideAccess`, whose entire purpose is to span every location.**

Not a security hole: it narrows, never widens, and no IDOR is reachable through
it. It is a correctness defect, and it broke the issue's criterion 2 for the most
ordinary real shape — a franchise owner who is `owner`/`admin` **and** assigned to
a store.

**The fix.** Org-wide callers now start at `null` and become non-null only when a
location was explicitly requested *and* validated against their organization.
`profiles.location_id` is a home-store preference, not a scope filter. The
single-location branch is unchanged.

**Why the original tests missed it.** Every org-wide fixture — `orgWide()` in the
unit tests and `dev-admin` in `01_dev_identity.sql` — had `location_id = NULL`, so
the org-wide-*with*-a-home-location path was never executed. The assertions were
already right; nothing ever put them under load.

**New coverage, in both layers.** Both were confirmed to fail against the old line
and pass against the new one:

- `tests/lib/api-auth.test.ts`: five tests (24 → 29). An org-wide profile with a
  `location_id` resolving to `null`, parameterised over all three org-wide roles;
  plus that such a caller can still narrow on request, and that a *refused* claim
  falls back to `null` rather than to the home store.
- `supabase/local/01_dev_identity.sql`: a third dev user,
  **`dev-owner@betterblend.local`** (`owner`, homed at Clifton, `outreach` role
  `editor`), added alongside the existing two rather than changing `dev-admin` —
  which would have traded one blind spot for another. `verify_dev_login.mts`
  gained four checks against it (12 → 16), and `supabase/local/README.md`
  documents it.

Root `./gates.sh` still green; the broken-file inventory below is byte-for-byte
unchanged (466 errors / 65 files), so this fix broke nothing new.

---

## Fix 2 — middleware matcher skipped any path containing `.svg` (post-audit)

The audit pass found one more real bug, one line.

**The defect.** `middleware.ts`'s matcher carried an unanchored extension clause:

```ts
matcher: ['/((?!_next/static|_next/image|favicon.ico|.*\\.svg).*)'],
```

The negative lookahead is evaluated against the **whole** remaining path, so
`.*\.svg` excludes any path merely *containing* `.svg`, not just ending in it.
Confirmed against the compiled regex:

```
/admin/territories/abc       GATED
/admin/territories/abc.svg   SKIPPED
/api/campaigns/abc.svg       SKIPPED
/api/blast/x.svg/send        SKIPPED   ← not even a plausible asset path
```

An excluded path does not run `refreshPlatformSession` at all, so an
unauthenticated request to `/api/blast/<id>.svg/send` reached its route handler
with no session check from middleware.

**Where it came from.** Outreach's matcher at `88e4860` had no such clause; it
arrived when I copied `apps/launch/src/middleware.ts`'s structure, which the spec
named as the canonical example to imitate. `apps/shell` and `apps/launch` carry
the identical pattern and are **deliberately untouched on this branch** — that is
a separate platform ticket. (`git diff origin/main..HEAD -- apps/launch` is empty;
the only `apps/shell` change on this branch remains the five-line `TOOL_META`
entry the spec required.)

**The fix — dropped the clause rather than anchoring it.** Both close the hole;
I chose removal because the exclusion protects nothing in this app: there is no
`public/` directory and not one `.svg` anywhere in the tree, and `_next/static`
already covers build assets. Anchoring to `(?!.*\.svg$)` would have preserved an
exclusion with no asset behind it — an opening with no upside — and left the same
subtlety for the next person to get wrong. A comment at the matcher now explains
the anchoring rule and points at the test.

**New coverage.** `tests/middleware.test.ts` — 14 tests asserting that ordinary
routes are gated, that build assets are skipped, and that five `.svg`-containing
paths (mid-path, trailing, and in a query string) are still gated. Six of them
fail against the old matcher, verified. One asserts the pattern excludes nothing
by file extension, so a future extension clause has to come with its own anchored
cases rather than silently reopening this.

Root `./gates.sh` green; `db:verify` 16/16; broken-file inventory unchanged at
466 errors / 65 files.

---

## Handoff inventory for LYS-413 / 414 / 415

`npx tsc --noEmit` in `apps/outreach`: **466 errors across 65 files**
(baseline at `88e4860`: 408 across 53). Per the spec's scope boundary the legacy
call sites were **not** ported.

**16 files newly broken by this ticket:**

| File | First error |
|---|---|
| `app/admin/layout.tsx` | Cannot find module `@/lib/auth` |
| `app/api/admin/api-usage/route.ts` | Cannot find module `@/lib/admin-auth` |
| `app/api/admin/businesses/[businessId]/enrich/route.ts` | Cannot find module `@/lib/admin-auth` |
| `app/api/admin/jobs/route.ts` | Cannot find module `@/lib/admin-auth` |
| `app/api/admin/territories/[id]/businesses/route.ts` | Cannot find module `@/lib/admin-auth` |
| `app/api/admin/territories/[id]/pipeline/discover/route.ts` | Cannot find module `@/lib/admin-auth` |
| `app/api/admin/territories/[id]/pipeline/enrich/route.ts` | Cannot find module `@/lib/admin-auth` |
| `app/api/admin/territories/[id]/route.ts` | Cannot find module `@/lib/admin-auth` |
| `app/api/admin/territories/route.ts` | Cannot find module `@/lib/admin-auth` |
| `app/api/blast/[id]/generate/route.ts` | `@/lib/api-auth` has no exported member `requireAuthAndTenant` |
| `app/api/businesses/import/route.ts` | same |
| `app/api/businesses/manual/route.ts` | same |
| `app/api/campaigns/[id]/businesses/route.ts` | same |
| `app/api/campaigns/[id]/route.ts` | same |
| `app/api/send-email/route.ts` | same |
| `lib/gmail-auth.ts` | Cannot find module `@/lib/auth`; `prisma.account` / `prisma.user` gone |

Four files left the broken set: `lib/auth.ts`, `lib/api-auth.ts`,
`app/api/tenant/route.ts`, `app/api/admin/tenants/route.ts`.

The mechanical part of the port is `requireAuthAndTenant(request)` →
`requireAuthAndScope(request)`, `requireAdmin()` → `requireOrgWideAccess(request)`,
and `ctx.tenantId` → `ctx.organizationId` / `ctx.territoryId` → `ctx.locationId`.
The eight `@/lib/admin-auth` routes also need a `request` argument threaded in,
since the old `requireAdmin()` took none.

### ⚠ `lib/gmail-auth.ts` is not a mechanical port — flag for Zach

Gmail sending read its OAuth tokens from the NextAuth `Account` table, populated
by `lib/auth.ts`'s Google provider, which requested `gmail.send` and
`gmail.readonly` scopes. **The platform's Google sign-in
(`packages/auth/src/client.ts::signInWithGoogle`) requests no Gmail scopes**, so
after this ticket there is no stored Gmail credential anywhere and no table to
put one in. Every outbound-email path (`app/api/send-email`, the blast cron,
reply polling) depends on this.

That is a design decision, not a repair: either the platform sign-in grows Gmail
scopes and somewhere to persist the refresh token, or Outreach sends through a
service (Resend, as Library does) instead of per-user Gmail. **It should not be
absorbed silently into LYS-413/414/415.**

---

## Assumptions and decisions beyond the spec

Spec assumptions 1–7 were applied as written; none was contradicted by the repo.
Additional calls made here, all in the conservative direction:

1. **The per-tool gate lives inside `requireAuthAndScope`.** Spec §4 mandates
   `requireRole(…, "outreach", "viewer")` but shows it in Launch's *layout*.
   Putting it only in a layout would leave every API route reachable by any
   platform user with a profile — e.g. a Library-only user. It runs after the
   profile checks and before any location resolution, so the IDOR ordering is
   unaffected.
2. **Staff with no `location_id` → 403** (above). The alternative, `locationId:
   null`, means "whole organization" downstream.
3. **A location lookup error → 500, not "not yours"** (above).
4. **`app/api/territories/select/route.ts` was left broken, not repointed.** It
   set the old territory cookie; it is a legacy-surface route LYS-413 will
   rebuild or delete, and `lib/location-context.ts` already exports the
   replacement setter.
5. **`lib/unsubscribe.ts` still reads `NEXTAUTH_URL` / `AUTH_SECRET` /
   `NEXTAUTH_SECRET`.** Those are env var *names*, not `next-auth` imports.
   Renaming them would invalidate live signed unsubscribe links and is out of
   scope; `apps/outreach/AGENTS.md` now says so explicitly so the names do not
   read as leftovers.
6. **One `as unknown as` cast in `middleware.ts`.** `@betterblend/auth` is built
   against Next 15; this app is on Next 14, so the two `NextRequest` types are
   structurally identical but nominally distinct. The cast is that version skew
   and is commented as such. Without it `middleware.ts` would have been a
   17th newly-broken file. Upgrading Outreach to Next 15 is its own ticket.
7. **Outreach dev port moved to 3003** and `NEXT_PUBLIC_OUTREACH_URL` defaults to
   it. Root `AGENTS.md` documents 3000/3001/3002 for three apps; Outreach is the
   fourth and had been on 3000, colliding with the shell.
8. **`apps/outreach/AGENTS.md` and `prisma/README.md` were updated.** Both
   documented the NextAuth model as current. Left alone they would have actively
   misdirected the next agent.

### Provisioning note for Zach

`public.user_roles` needs an `('outreach', …)` row per user who should reach the
tool — `requireAuthAndScope` returns 403 without one. Its DDL is not in this repo
(hosted-project only, per `002_spine.sql:12`), so no role values were invented and
none were added; `viewer` / `editor` / `admin` from `@betterblend/auth` are used
as-is.

### Not done, deliberately

Nothing in the Definition of Done was skipped. `apps/outreach/gates.sh` typecheck
is red by design — that is the inherited LYS-411 posture, recorded above.
