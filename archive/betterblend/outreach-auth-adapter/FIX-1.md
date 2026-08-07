# Fix request 1 — LYS-412 (from the orchestrator, after verification)

Your work verified clean on everything else. Root gates green, all 12 `db:verify`
checks passed against real RLS on a database I wiped and rebuilt from your
documented runbook, the middleware exemptions check out, and I agree with all
four of your declined review findings. One real defect, found by a probe your
fixtures don't reach.

## The defect

**An org-wide caller who also has a `profiles.location_id` is silently narrowed
to that one location.**

`lib/api-auth.ts:212`:

```ts
let locationId: string | null = profile.location_id;
if (requestedLocationId) { … }
```

For an org-wide caller with no requested location, `locationId` comes back as
their own `profile.location_id` while `orgWide` is `true`. Any route that filters
by `locationId` when non-null — **including routes behind `requireOrgWideAccess`,
whose entire purpose is to act across every location** — then shows that user
only their home store's data.

This is not a security hole. It narrows, never widens, and no IDOR is reachable
through it. It is a correctness defect, and it breaks the issue's criterion 2
("hq role reads across locations") for the most ordinary real-world shape: a
Better Blend franchise owner who is both `owner`/`admin` **and** assigned to a
store. That user is not hypothetical — it is the common case.

## Why your tests didn't catch it

`01_dev_identity.sql` seeds `dev-admin` with `location_id = NULL`, so the
org-wide-**with**-a-home-location path is never exercised — not by the 24 unit
tests, and not by `db:verify`. Your assertion is already the correct one; the
fixture just never puts it under load.

Reproduction (I ran exactly this):

```bash
MASON=$(docker exec supabase_db_outreach psql -U postgres -d postgres -tAc \
  "select id from public.locations where name='Mason' limit 1")
docker exec supabase_db_outreach psql -U postgres -d postgres -c \
  "update public.profiles set location_id='$MASON' where email='dev-admin@betterblend.local'"
npx tsx supabase/local/verify_dev_login.mts
```

```
── dev-admin@betterblend.local (admin, org-wide) ──
  FAIL criterion 2 — spans every location (null filter)
        expected null, got "20141c09-e7aa-4ca3-a139-b6663d09ea6e"
```

(I reverted the fixture row afterwards; the database is back to its seeded state.)

## What to change

1. **The fix.** An org-wide caller's `locationId` starts at `null` and becomes
   non-null only when a location was explicitly requested *and* validated against
   their organization. Their own `profile.location_id` is a home-store preference,
   not a scope filter — an org-wide role means "all locations" until the caller
   asks to narrow.

2. **Cover the regression in both layers.** A unit test in
   `tests/lib/api-auth.test.ts` with an org-wide profile that has a
   `location_id`, asserting `locationId === null`; and a fixture in
   `supabase/local/` that reaches this path so `db:verify` would catch it —
   a third dev user (an org-wide one homed at a store) is the obvious way,
   rather than changing `dev-admin` and losing your existing coverage.

3. Re-run root `./gates.sh` and the full `db:verify`, and confirm the previously
   passing checks still pass.

4. Update `.agent/SUMMARY.md`: what the defect was, the fix, and the new tests.

## Explicitly NOT in scope

- Do not touch anything else. No refactors, no drive-by cleanups, no revisiting
  the declined review findings — I reviewed those and agree with your reasoning.
- Do not port legacy call sites. The scope boundary is unchanged.
- `db:local` not being idempotent (re-running against a populated database fails
  on `type "OpportunityStatus" already exists`) is a known rough edge. **Leave
  it.** It is Zach's call whether to spend anything on it.

## When done

Commit as `fix(LYS-412): …` on the same branch, then:

```
~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/outreach-auth-adapter finished
```

A cross-vendor Codex review pass runs after this lands, so leave the tree clean
and the local Supabase in a state `db:verify` can run against.
