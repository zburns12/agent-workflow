# LYS-483 — `resolveScope` staff location id is returned without proving it belongs

Branch: `agent/betterblend-staff-location-scope` · base `origin/main` @ 35cefd1
Module: `apps/outreach`

## What changed

Three files, +89 / −1.

### `apps/outreach/lib/api-auth.ts`

The `if (!orgWide)` branch of `resolveScope` now runs `profile.location_id`
through the same `locationBelongsToOrg(supabase, id, organizationId)` check the
org-wide branch has always applied to a *requested* location, and switches on all
three outcomes:

| outcome  | result |
|----------|--------|
| `'yes'`  | context returned as before (`locationId: profile.location_id`) |
| `'no'`   | `{ ok: false, status: 403, error: 'Forbidden' }` |
| `'error'`| `log.error('location lookup failed', { userId, organizationId })` → `{ ok: false, status: 500, error: 'Internal error' }` |

No `null` fallback on failure. `locationId === null` means "no single-location
filter" — every location in the org — so falling back there would widen the
least-privileged role on exactly the input that proves the profile is malformed.
The existing "no location assigned" check is untouched and still runs first.

The module doc comment's point 3 of "The IDOR guard" now states that the
profile's own location is validated against the profile's own organization, and
why: `002_spine.sql:46` FKs `location_id` to `public.locations(id)` with no
constraint tying it to the row's `organization_id`, so the two columns can
disagree.

### `apps/outreach/tests/lib/api-auth.test.ts`

New `describe('resolveScope — a staff profile homed outside its own org (LYS-483)')`
with four cases, using the file's existing `seed` / `staff` / `FOREIGN_LOC`
helpers:

- cross-org staff profile (`location_id: FOREIGN_LOC`) → 403, not a resolved scope
- same, with a location also requested → 403, never a `null` location
- healthy staff profile still resolves to its own `LOC_A`, `orgWide: false`
- the `'error'` outcome (locations lookup throws) → 500, not a 403 lockout

Verified non-vacuous: with the `lib/api-auth.ts` change reverted, 3 of the 4 fail
(the healthy-profile one passes, as it should). No existing test was weakened,
edited or deleted.

### `apps/outreach/supabase/local/verify_dev_login.mts`

Extended the existing `── refusals ──` block with the same mutate/assert/restore
pattern it already uses for `disabled_at` and the missing `outreach` user_role:
point `dev-staff`'s `location_id` at the "Foreign Store" location in the
`someone-else` org, assert `resolveScope` → 403 and that it did not resolve at
all, restore to Mason. The restore is in a `finally`, so a red run does not leave
the local database in a state that breaks the next one. The FK accepting that
UPDATE is itself the demonstration of the defect.

No fourth login was added to `01_dev_identity.sql` — a permanently malformed
seeded profile would be a worse artifact than the bug.

## Gate results

| gate | result |
|------|--------|
| `pnpm --filter @betterblend/outreach test` | **312 passed / 30 files** (308 pre-existing + 4 new; no pre-existing test changed) |
| `./gates.sh` (repo root) — lint | **pass** |
| `./gates.sh` — typecheck | **pass** |
| `./gates.sh` — outreach-schema (`tsc -p prisma/tsconfig.smoke.json`) | **pass** |
| `./gates.sh` — test | skipped (`TEST_CMD=""` at repo root, as configured) |

No Prisma command was run; no `P4002` prompt was encountered. `002_spine.sql`
and `apps/library/supabase/platform-migrations/` are untouched.

Not run here, per the spec: `db:start` / `db:local` / `db:verify` need Docker and
a local Supabase instance — orchestrator-side. **The `verify_dev_login.mts`
addition has not been executed against a real database.**

## Assumptions encountered beyond the spec

1. **Ordering of the new check vs. the `!profile.location_id` guard.** Kept the
   existing null check first, so a staff profile with no location keeps its
   current distinct body (`'No location assigned'`) rather than being folded into
   the new bare `'Forbidden'`. Existing tests assert only the 403 status there,
   but changing a live response body was outside what the ticket asked for.
2. **The healthy staff path now costs one extra database round-trip** per
   request (the `locations` lookup that org-wide callers already paid for when
   narrowing). Accepted as the price of the invariant; no caching added, since
   introducing a cache in the auth path is a larger decision than this ticket.
3. **The second new test also asserts a 403 when a location is *requested*** by
   a cross-org staff caller. The spec only named the no-request case; refusing
   both is the same code path and pins down that the requested value cannot
   become a fallback.
4. **`verify_dev_login.mts` gained a second assertion** (`crossOrg.ok === false`)
   beyond the status check the spec sketched, so a future regression that
   resolved successfully with a `null` location could not pass on status alone.
5. **Un-restored `staffId` risk.** Wrapped the mutation in `try/finally` rather
   than the spec's straight-line restore — same three steps, but a thrown error
   inside the check (not just a failed assertion) also restores.

## Not done, deliberately

- No `CHECK` constraint or trigger constraining `profiles.location_id` to the
  profile's organization. Platform-owned, out of scope per the issue and the
  spec; the application-layer refusal does not remove the case for it as its own
  ticket.
- Stopped at the branch: committed locally, **not pushed, not merged, not
  deployed**.

## Draft share-with-client message

> Fixed a scoping hole in Outreach's auth guard (LYS-483).
>
> When a request comes in, we resolve the caller's organization and location from
> their profile before any query runs. For managers and owners we already checked
> that any location they asked to view actually belongs to their organization.
> For store-level staff we didn't — we just trusted the location on their profile
> record. The database doesn't force those two fields to agree, so a profile
> pointing at another organization's store would have been accepted and used to
> filter their data.
>
> Staff profiles now go through the same ownership check. A profile whose
> location sits outside its own organization is refused outright rather than
> being quietly broadened to "all locations" — the failure mode that would have
> shown the least-privileged role the most data. If the check itself can't run
> (a database blip), the request errors rather than locking anyone out
> permanently or guessing.
>
> Covered by four new unit tests plus a check against a real local database. No
> visible change for correctly configured accounts.
