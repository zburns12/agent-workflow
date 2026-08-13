# LYS-493 — `requireSuperAdmin` across admin routes + page-callable scope guard

Branch: `agent/betterblend-outreach-admin-guards` · Base: `origin/main` @ `97a05cd`
Module: `apps/outreach`. **Not merged, not pushed, not deployed.**

## What changed

### 1. Two new guards in `lib/api-auth.ts`

`requireSuperAdmin(request)` — wraps `requireAuthAndScope`, then narrows to
`role === 'super_admin'` exactly. This is the port of the pre-LYS-412
`requireAdmin` (a global Lysten-operator boolean), **not** `requireOrgWideAccess`,
which also admits `admin` and `owner` — and `owner` is the franchise-owner shape.
The doc comment states all three required points: the non-equivalence and why;
that unscoped queries are tolerable only behind this guard and any future
loosening must add org scoping in the same change; and the accepted behaviour
change (an operator now also needs an `outreach` `user_roles` row, because this
guard wraps `requireAuthAndScope` rather than taking its own auth path).

`requireAuthAndScopeForPage()` — same `resolveScope` call, reachable from a
Server Component with no `NextRequest`. Reads the untrusted `active-location-id`
cookie via the existing `getRequestedLocationIdFromCookies()`. Fails closed:
every `!result.ok` (401, 403, 500) redirects to `/not-authorized`, with the 500
class logged via `log.error` first so an infrastructure failure is
distinguishable from a refusal. `redirect()` throws, so `Promise<AuthContext>` is
honest — there is no falsy value a caller can forget to check. `next/navigation`'s
`redirect` is already used by nine App Router pages in this app; the import is clean.

**No pages were ported.** The guard is the deliverable; consumers come later.

### 2. All ten `app/api/admin/*` routes swapped

Every route now imports `{ requireSuperAdmin, isAuthError }` from `@/lib/api-auth`
and nothing from the deleted `@/lib/admin-auth`. Handlers that took no `request`
(`users` GET, `territories` GET) or `_request` (enrich, several territory
handlers) gained/renamed the parameter; Next passes it.

### 3. `users` GET rewritten against `public.profiles`

No Prisma — `profiles` is a spine table and `prisma.user` was dropped in LYS-412.
Reads through `createServerClientFromCookies()`, selecting
`id, name, email, role, location_id, disabled_at, created_at`, with location names
fetched as a second batched query and joined in JS (the `fetchSpineByIds` shape).

### 4. `app/admin/jobs/page.tsx` — status vocabulary (follow-up commit)

Caught by a cross-vendor audit after the first commit, and half a bug I
introduced. LYS-411 renamed the terminal `PipelineJobStatus` from `completed` to
`succeeded`. The page still sent `?status=completed` and keyed its badge
style/icon maps on `completed`. Against the repaired route — which drops an
unrecognised status rather than sending an undefined enum label to Postgres —
selecting "Completed" **silently returned every job**, with no error anywhere,
and `succeeded` jobs fell through to the grey `pending` style with no icon.

Fixed in the page, not the route: the options are now generated from a
`JOB_STATUSES` literal covering the real enum (`pending`, `running`, `succeeded`,
`failed`, `cancelled`), and both badge maps key on the same set, with `cancelled`
gaining a slate/`Ban` treatment. **No `completed -> succeeded` mapping was added
at the route boundary** — that would enshrine the dead vocabulary at the seam and
leave the page wrong permanently.

The page cannot import `PipelineJobStatus`: it is a client component, and pulling
in `@prisma/client` would drag the Prisma runtime into the browser bundle. So the
statuses stay literals and `tests/api/admin-jobs-status.test.ts` pins them to the
enum instead. Nothing typechecks across that seam — the page's option value is a
string and the route's parameter is a string — so a test is the only thing that
can hold it.

### 5. Docs

`apps/outreach/AGENTS.md`: the "Adding a new admin API route" section's claim that
`requireOrgWideAccess` "is the same context" as the old admin gate is gone,
replaced by a two-row table (operator-only → `requireSuperAdmin`; franchise-HQ →
`requireOrgWideAccess` **and** org-scope every query) plus a plain statement that
they are not interchangeable and why. "Adding a new tenant-facing screen" gained
the page-guard rule. The `lib/` map lists all four guards. The Conventions line
"Server components fetch directly via Prisma" now says that is about transport,
not a licence to skip the guard. Added two `What NOT to Do` entries.

## Live / parked, per handler

Verified against the generated client, not assumed.

| Route | Handler | Disposition |
|---|---|---|
| `jobs/route.ts` | GET | **Live** (repaired — see below) |
| `api-usage/route.ts` | GET | **Live** — `getApiUsageSummary` typechecks clean against `ApiUsageLog` |
| `users/route.ts` | GET | **Live** (rewritten) |
| `businesses/[businessId]/enrich/route.ts` | POST | **Live-by-its-own-body**, caveat below |
| `territories/route.ts` | GET, POST | Parked 501 |
| `territories/[id]/route.ts` | GET, PATCH, DELETE | Parked 501 |
| `territories/[id]/businesses/route.ts` | GET | Parked 501 |
| `territories/[id]/businesses/[businessId]/route.ts` | GET, PATCH | Parked 501 |
| `territories/[id]/pipeline/discover/route.ts` | POST | Parked 501 |
| `territories/[id]/pipeline/enrich/route.ts` | POST | Parked 501 |

Parked handlers run the guard first, then return
`501 { error: 'Territory administration is being reported onto platform locations (LYS-493 parked; see LYS-391)' }`.
Dead bodies were deleted, not commented out. They answered 500 before this change,
so 501-with-explanation loses nothing.

The `territories/[id]/businesses/[businessId]` handlers were checked individually
rather than parked by association, as the spec asked — both are dead. GET's
`getBusinessDetailById` includes `sourceRecords` (SourceRecord deleted in LYS-411);
PATCH writes `needsReview` / `reviewReason` / `contactQualityScore` /
`outreachReadiness`, none of which survive on `Business`.

## Decisions taken beyond the spec

1. **`listAllJobs` is not live** — the spec listed it as live; it is not.
   It `include`s the deleted `territory` relation and passes a bare string into
   the `PipelineJobStatus` enum column. Repairing it inside `lib/admin-db.ts`
   was tried and reverted, because `admin-db.ts` cannot reach zero errors here:
   its other dead functions (`createSourceRecord`, `updateTerritoryStats`,
   `getNormalizedIndex`, `markForReview`, `logApiUsage`) are still imported by
   `lib/pipeline/discovery.ts` and `enrichment.ts`, which are LYS-414 work.
   Instead `jobs/route.ts` now queries `prisma.pipelineJob` directly, with an
   unrecognised `?status=` dropped rather than sent to Postgres. **`admin-db.ts`
   is untouched**, per the spec's fallback. The admin jobs page renders
   `job.territory?.name || '-'`, so the missing relation degrades to a dash — but
   the page's *status* vocabulary did need a change, which I missed in the first
   pass; see section 4.
2. **`users` GET is org-scoped**, filtered by `ctx.organizationId`. The spine's
   RLS (`"Users can view org profiles"`) already limits the read to the caller's
   own org even for a `super_admin`, so an unscoped query would silently return
   the same rows — but the explicit filter makes the route correct on its own
   terms rather than by depending on a policy defined in another repo. Same
   reasoning as `locationBelongsToOrg`. The old `prisma.user.findMany()` was
   global; nothing observable is lost.
3. **The `users` response shape changed and the admin users page was left alone.**
   `app/admin/users/page.tsx` is already non-functional independently of this
   change: it fetches `/api/admin/shops` and `/api/admin/shops/{id}/members`,
   routes that do not exist in this repo, and consumes a `shopMemberships` field
   the route it calls never returned even before LYS-493. It throws before it
   renders a user. Porting it is page work the spec excluded; the new response
   keeps the `{ users: [...] }` envelope and returns
   `{ id, name, email, role, disabledAt, createdAt, location: { id, name } | null }`.
   **Flagged for whoever picks up the admin UI port.**
4. **`businesses/[businessId]/enrich` was guard-swapped, not parked.** Its own
   body touches only live models (`Business`, `enrichmentAttempts`). But it calls
   `enrichSingleBusiness` from `lib/pipeline/enrichment.ts`, which carries 28 type
   errors and is LYS-414 scope — so it will still 500 at runtime, exactly as it
   does today. Parking it would have required inventing a second, non-territory
   parking message and pre-empting LYS-414's decision. Recorded rather than
   guessed.
5. **Parked handlers dropped their unused second parameter** (`{ params }`)
   rather than keeping it as `_context` — the underscore prefix is not exempt
   from this repo's `@typescript-eslint/no-unused-vars` config, and lint failed
   on it. Fewer parameters is always assignable, so Next's route type check is
   unaffected.

## Tests

`tests/lib/api-auth.test.ts` extended in place using the existing
`seed`/`makeClient` fake-client harness — no parallel harness, nothing weakened
or deleted. Added mocks for `next/headers` (the page guard's cookie) and
`next/navigation` (a `redirect` that throws like the real one, so a guard that
redirected and kept going still fails).

- `requireSuperAdmin`: `super_admin` passes with full context; **`owner` → 403**
  (the audit's headline case); `admin` → 403; `staff` → 403; no session → 401;
  operator with no `outreach` tool role → 403; disabled operator → 403. One case
  asserts `isOrgWideRole` is `true` for `admin`/`owner` *and* that
  `requireSuperAdmin` still refuses them — the exact set the two guards differ on.
- `requireAuthAndScopeForPage`: valid caller returns the same context
  `resolveScope` does; the cookie is read and validated; a foreign cookie
  resolves to `null` and never to itself; 401, 403 and 500 each redirect to
  `/not-authorized` (asserted via both the throw and the recorded call).

New `tests/api/admin-users.test.ts` (6): guard refusal returned unchanged and no
fall-through to the body; the profile list with location names joined; a foreign
org's profile never returned; a 500 with an opaque body on read failure; the list
still renders when only the location lookup fails.

New `tests/api/admin-guards.test.ts` (31): the coverage half of the DoD — a source
scan asserting all ten routes import `requireSuperAdmin` from `@/lib/api-auth`,
that every exported handler has exactly one `await requireSuperAdmin(` paired with
an `isAuthError` early return, and that no admin route mentions
`requireOrgWideAccess` / `requireAuthAndScope` / `requireAdmin` / `admin-auth` in
code. Combined with the unit tests, this is what proves "a franchise `owner`
receives 403 from **every** `/api/admin/*` route". A source scan rather than a
behavioural sweep because calling the handlers would mean mocking away the guard
under test.

New `tests/api/admin-jobs-status.test.ts` (6): pins `app/admin/jobs/page.tsx`'s
status literals to `Object.values(PipelineJobStatus)` — every offered filter
option is a real enum value (so the page can never send something the route
discards), every enum value is offered (so the list cannot fall behind the schema
the way `completed` did), neither the options nor the badge maps mention
`completed`, and both badge maps cover the enum exactly. A first assertion checks
the enum and the parsed page list are both non-empty, so a moved file cannot turn
the subset assertions into vacuous passes. **Verified it bites**: reintroducing
`'completed'` in the page fails three of the six.

## Gate results

| Gate | Result |
|---|---|
| `./gates.sh` (repo root) | **PASS** — lint, typecheck, outreach-schema, test all green |
| `pnpm --filter @betterblend/outreach test` | **369 passed / 33 files** (312 / 30 on base — +57, none removed) |
| `npm run lint` (apps/outreach) | exit 0 |

`npx tsc --noEmit` in `apps/outreach`:

- base commit `97a05cd`: **466 errors**
- this branch: **453 errors** (strictly lower)
- **zero errors in every file this task touched** (verified by filtering the
  output to `app/api/admin/**`, `app/admin/jobs/page.tsx`, `lib/api-auth.ts`,
  `tests/api/admin-*`, `tests/lib/api-auth.test.ts`)

Note that `./gates.sh`'s `typecheck` gate does **not** cover this — `pnpm
typecheck` skips `apps/outreach` app-wide by design (documented in `gates.sh`
itself), so the app-wide `tsc --noEmit` above was run separately. It is what
caught two `--downlevelIteration` errors in the new test file that gates.sh
reported green through.

The remaining 453 are the known LYS-413/414/415 backlog — `lib/admin-db.ts` (31),
`lib/pipeline/*`, and the legacy tenant screens. `app/admin/layout.tsx` still
imports the deleted `@/lib/auth`; that is a page port, out of scope here.

No Prisma command beyond `prisma generate` was run. No dependencies added. No
migration authored. `middleware.ts`, `supabase/`, and the email/engagement code
were not touched.

## Follow-ups this surfaced

- `lib/admin-db.ts`: after parking, 14 of its functions are no longer imported by
  any route (`createTerritory`, `listTerritories`, `getTerritoryById`,
  `updateTerritory`, `deleteTerritory`, `listBusinessesForTerritory`,
  `getBusinessDetailById`, `updateBusinessAdminFields`, `createPipelineJob`,
  `completeJob`, `failJob`, `getJobById`, `listJobsForTerritory`,
  `listSourceRecordsForJob`). Left in place — several are the shapes the Railway
  worker will want, and deleting them is a bigger diff than this ticket warrants.
- `app/admin/users/page.tsx` and `app/admin/layout.tsx` need porting (see
  decisions 3 and the tsc note).
- The territory admin UI under `app/admin/territories/**` now talks to endpoints
  that answer 501. It answered 500 before, so no regression — but it should be
  hidden or rebuilt alongside LYS-391.
- **Other legacy vocabularies may have drifted the same way `completed` did.**
  The jobs status enum was caught; nothing has swept the remaining admin/tenant
  screens for string literals that no longer match the LYS-411 schema. These are
  invisible to `tsc` because both sides of the seam are `string`. Worth a pass
  during the LYS-414/415 page ports, with the same pin-to-the-enum test shape.

## Draft message for Zach

> LYS-493 is on `agent/betterblend-outreach-admin-guards` — not pushed.
>
> The ten `/api/admin/*` routes now sit behind a new `requireSuperAdmin` guard
> instead of the `requireAdmin` LYS-412 deleted. That's operator-only, exactly as
> you decided: a franchise `owner` gets a 403, which is what the mechanical swap
> to `requireOrgWideAccess` would have quietly given away — pipeline control and
> paid enrichment triggers. There's a test asserting the `owner → 403` case and a
> second one asserting all ten routes actually call the guard, so a new admin
> route can't land without one.
>
> Also added `requireAuthAndScopeForPage()` so a Server Component can get an
> `AuthContext` without a request — that gap is why a porter would have dropped
> the check or hand-rolled a weaker one. No pages ported; that's the next ticket.
>
> Two things worth knowing. An operator now needs an `outreach` role row as well
> as `super_admin` — that's a data grant, not a code change, and it's the price
> of every guard sharing one auth path. And the six territory-path handlers are
> parked at 501 with an explanation rather than rewritten onto locations; they
> 500'd before, and reporting territories onto locations is LYS-391 engine work,
> not a rename.
>
> One bug fell out of review that's worth flagging because it's a pattern, not a
> one-off. The admin jobs page still filtered on `?status=completed`, which
> LYS-411 renamed to `succeeded` — so an operator picking "Completed" quietly got
> *every* job back, no error. Fixed in the page and pinned to the enum by a test.
> Nothing typechecks across that seam (string in, string out), so there are
> probably more stale literals like it in the screens LYS-414/415 still has to
> port. I've noted it as a follow-up rather than gone hunting here.
>
> `./gates.sh` is green. `tsc` in outreach went 466 → 453 errors, with zero in any
> file I touched. Full write-up in `.agent/SUMMARY.md` at the worktree root.
