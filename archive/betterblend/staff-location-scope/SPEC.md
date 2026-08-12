# Spec: betterblend / staff-location-scope

- Linear issue: https://linear.app/lysten/issue/LYS-483/resolvescope-staff-location-id-is-returned-without-proving-it-belongs
- Repo: ~/code/betterblend/platform · module: apps/outreach · tier: A
- Routing: clarity=high blast=high failure-cost=high → T3
- Branch: agent/betterblend-staff-location-scope
- Base: origin/main @ 35cefd1

## Task

`resolveScope` in `apps/outreach/lib/api-auth.ts` validates a location for
org-wide callers but not for single-location ones, and that asymmetry is the
bug. The org-wide branch runs a requested location through
`locationBelongsToOrg(supabase, id, organizationId)` before returning it; the
staff branch returns `profile.location_id` after a null check and nothing else.

Nothing in the spine makes those two columns agree. `002_spine.sql:46` is a
plain FK — `location_id UUID REFERENCES public.locations(id) ON DELETE SET
NULL` — with no constraint tying the referenced location to the profile's own
`organization_id`. So a `staff` profile in org A whose `location_id` points at a
location in org B resolves to `{ organizationId: orgA, locationId: locB,
orgWide: false }`: an inconsistent scope, accepted silently.

Run the staff branch's `profile.location_id` through the same
`locationBelongsToOrg` check and refuse when it fails.

## The fix, precisely

In the `if (!orgWide)` branch of `resolveScope` (currently ~line 191), after the
existing `!profile.location_id` check, call
`locationBelongsToOrg(supabase, profile.location_id, organizationId)` and switch
on all three outcomes:

- `'yes'` → return the context as it does today.
- `'no'` → `{ ok: false, status: 403, error: 'Forbidden' }`.
- `'error'` → log and `{ ok: false, status: 500, error: 'Internal error' }`,
  mirroring the org-wide branch's handling of the same outcome exactly.

**Do not fall back to `null` on failure.** `locationId === null` means "no
single-location filter" — every location in the org. Falling back there would
widen the least-privileged role on exactly the input that proves something is
wrong. That inversion is the whole point of the ticket; the module's header
comment already documents the invariant ("null only when `orgWide` is true").

Match the surrounding style: the 403 body stays a bare `'Forbidden'` (the file
deliberately keeps detail out of auth-failure responses and puts it in the log),
and the `'error'` case logs via the existing `log.error` with `userId` and
`organizationId`, never the error text to the caller.

Update the module's doc comment — point 3 of "The IDOR guard" currently reads
"Single-location callers ('staff') get their profile's `location_id` and nothing
else", which will no longer be the whole truth. State that the profile's own
location is validated against the profile's own organization too, and say why
(the FK does not constrain it).

## Definition of done

- [ ] A staff profile whose `location_id` is outside its `organization_id` is
      refused, not accepted
- [ ] The refusal is a 403 — never a `null` location, never a widened scope
- [ ] The `'error'` outcome returns 500 and logs, matching the org-wide branch
- [ ] Unit test in `apps/outreach/tests/lib/api-auth.test.ts` covering the
      cross-org staff profile (403), the healthy staff profile (still resolves
      to its own location), and the lookup-failure case (500)
- [ ] `apps/outreach/supabase/local/verify_dev_login.mts` gains a check that
      covers the same cross-org staff profile against the real local database
- [ ] Module doc comment updated as described above
- [ ] `pnpm --filter @betterblend/outreach test` green (308 existing tests must
      stay green — several assert the current staff behaviour)
- [ ] `./gates.sh` passes in the worktree, run from the repo root
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, assumptions
      encountered beyond this spec, and a drafted share-with-client message
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.

## How to cover this in `supabase/local/`

Do **not** add a fourth seeded login to `01_dev_identity.sql`. That file mints
password-authenticated accounts and seeding a permanently-malformed profile
there is worse than the thing being tested.

Instead extend the existing `── refusals ──` block at the bottom of
`verify_dev_login.mts`. It already establishes exactly this pattern — mutate a
row with `sql(...)`, assert the resolver's response, restore the row — for
`disabled_at` and for the missing `outreach` user_role. The new check is the
same three steps:

```
sql(`update public.profiles set location_id = '${foreign}' where id = '${staffId}'`);
const crossOrg = await resolveScope(c, null);
check('staff homed outside its org → 403', !crossOrg.ok && crossOrg.status, 403);
sql(`update public.profiles set location_id = '${mason}' where id = '${staffId}'`);
```

`foreign`, `mason`, `staffId` and the signed-in client `c` are all already in
scope in that block. The FK permits this UPDATE — that permissiveness is the
defect being demonstrated, so the fixture doubles as the proof.

Restore the row even if the check fails, so a red run does not leave the local
database in a state that breaks the next one.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the
  conservative judgment call and record it in `.agent/SUMMARY.md`.
- Follow AGENTS.md. Minimal diff: touch nothing unrelated to the task.
- **Do not change `002_spine.sql` or any file under `apps/library/supabase/platform-migrations/`.**
  A `CHECK`/trigger constraining `profiles.location_id` to the profile's
  organization is platform-owned and explicitly out of scope for this ticket —
  the issue says so. Application-layer fix only.
- **Never accept Prisma's `P4002` fix.** Adding `"public"` to the datasource's
  `schemas` makes Prisma believe it owns the platform spine and propose dropping
  every org, location and profile. It reads like resolving drift. See root
  AGENTS.md → Database conventions. You should not need any Prisma command for
  this task; if one demands that change, stop.
- Do not run `db:start` / `db:local` / `db:verify` yourself — they need Docker
  and a local Supabase instance. Write the `verify_dev_login.mts` change and let
  the orchestrator run it. Your runnable check is the vitest suite.
- Do not weaken or delete an existing test to make the suite pass. If an
  existing assertion genuinely conflicts with the fix, say so in SUMMARY.md
  rather than editing it quietly.
- If gates fail: fix using the failure output, retry ONCE. If still failing,
  stop and write what you tried and the remaining failure to `.agent/SUMMARY.md`.
- When done, run:
  `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/staff-location-scope finished`
  (or `gates-failed`).

## Canonical examples

- `apps/outreach/lib/api-auth.ts` — the org-wide branch's handling of
  `locationBelongsToOrg`'s three outcomes (~line 213) is the exact shape to
  mirror in the staff branch, including the 500-on-`'error'` and the log call.
- `apps/outreach/tests/lib/api-auth.test.ts` — the fake Supabase client
  (`makeClient` / `seed`) and the `ORG` / `OTHER_ORG` / `FOREIGN_LOC` constants
  are already there; a cross-org staff profile is `seed({ ..., role: 'staff',
  location_id: FOREIGN_LOC })`. Follow the file's existing describe/it style.
- `apps/outreach/supabase/local/verify_dev_login.mts` — the `── refusals ──`
  block's mutate/assert/restore pattern, as quoted above.

## Assumptions (made by the spec-writer — review these first)

1. Refusal status/body was specified as 403 `'Forbidden'` rather than a distinct
   message like `'Location outside organization'` → chose the bare `'Forbidden'`
   because every other 403 in this file is deliberately detail-free and the
   header comment says an auth-failure body is not a debugging channel. The
   distinguishing detail goes to the log instead.
2. The `'error'` outcome for the staff lookup was not specified in the ticket →
   chose 500 + log, mirroring the org-wide branch, because the file's own
   comment on `locationBelongsToOrg` says an infrastructure blip must not be
   reported as `'no'`. For staff, `'no'` now means a hard 403, so collapsing
   `'error'` into it would turn a transient database blip into a lockout.
3. The ticket says "plus a `supabase/local/` fixture" without saying which file →
   chose extending `verify_dev_login.mts`'s refusals block over adding a seeded
   user to `01_dev_identity.sql`, because that block already does exactly this
   mutate/restore dance twice and a permanently malformed seeded profile would
   be a worse artifact than the bug.
4. Whether the worker should run `db:verify` → chose no (Docker + local Supabase
   is orchestrator-side verification per Zach's instruction). The worker's
   acceptance signal is the vitest suite; the orchestrator runs the real
   database pass before the PR.
5. A CHECK constraint on the spine is listed in the issue as "consider" →
   excluded from scope, as the issue itself says it is platform-owned and
   belongs in its own ticket.
