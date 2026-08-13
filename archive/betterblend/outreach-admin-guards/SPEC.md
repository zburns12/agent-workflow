# Spec: betterblend / outreach-admin-guards

- Linear issue: https://linear.app/lysten/issue/LYS-493/lys-413-unit-1-requiresuperadmin-across-admin-routes-page-callable
- Repo: ~/code/betterblend/platform · module: apps/outreach · tier: A
- Routing: clarity=high blast=high failure-cost=high → T3
- Branch: agent/betterblend-outreach-admin-guards
- Base: origin/main @ 97a05cd

## Task

Land the two auth criteria the LYS-412 audit folded into LYS-413, minus
anything email-related. Both are silent traps for a later porter, and both are
decisions already made — do not re-litigate them:

1. The ten `app/api/admin/*` routes get a new **`requireSuperAdmin`** guard
   (operator-only), NOT a mechanical swap to `requireOrgWideAccess`. The old
   `requireAdmin` gated on a global Lysten-operator boolean; `requireOrgWideAccess`
   admits every franchise `owner`/`admin`, which would hand customers pipeline
   control and paid-enrichment triggers. Zach decided 2026-08-12: **all ten
   routes are operator-only**, preserving pre-LYS-412 behaviour exactly.
2. A **page-callable scope guard** is exported so Server Components can obtain
   an `AuthContext` without a `NextRequest`. Today `requireAuthAndScope` and
   `requireOrgWideAccess` both need a request; a porter converting a page has
   no guard to call and will either drop the check or hand-roll a weaker one.

Plus the documentation half of the trap: `apps/outreach/AGENTS.md`'s
"Adding a new admin API route" section currently states the org-wide swap "is
the same context" as the old admin gate. That sentence is the audit finding in
prose form — correct it.

## Verified facts you can rely on (checked against origin/main during scoping)

- Every admin route imports `requireAdmin, isAdminError` from
  `@/lib/admin-auth`, which **was deleted in LYS-412**. All ten files are dead
  imports today; the app-wide `tsc --noEmit` is knowingly red partly because
  of them. Nothing you do here can make these routes MORE broken.
- The old `requireAdmin` (recovered from git history, commit `1047f60^`):
  session check → 401; `!session.user.isAdmin` → 403; returns `{ userId }`.
  A global boolean, no org, no location.
- The greenfield schema has **no `Territory`, no `SourceRecord`, no `User`
  model, and `Business` has no `territoryId`**. Therefore in `lib/admin-db.ts`:
  `createTerritory`, `listTerritories`, `getTerritoryById`, `updateTerritory`,
  `deleteTerritory`, `updateTerritoryStats`, `listBusinessesForTerritory`
  (filters on `territoryId`), `getNormalizedIndex`, `listJobsForTerritory`
  (verify — it may query PipelineJob by a dead column), `createSourceRecord`,
  `listSourceRecordsForJob` are dead against the generated client. Live:
  `listAllJobs`, `getApiUsageSummary`, `logApiUsage`, the PipelineJob CRUD
  (`createPipelineJob` etc.), `getBusinessDetailById`,
  `updateBusinessAdminFields`, `markForReview` (verify the fields they touch
  still exist on `Business`).
- `getRequestedLocationIdFromCookies()` already exists in
  `lib/location-context.ts:30`. `resolveScope(supabase, requested)` takes a
  client, not a request — it is already the right shape for pages.
- `/not-authorized` is a public route in `middleware.ts` — safe redirect
  target for a failed page guard.
- Root `gates.sh` now runs `pnpm test` (vitest) since PR #12. Your new tests
  WILL execute as a gate. `pnpm typecheck` still skips apps/outreach app-wide.

## The work

### 1. `requireSuperAdmin` in `apps/outreach/lib/api-auth.ts`

```ts
export async function requireSuperAdmin(
  request: NextRequest,
): Promise<AuthContext | NextResponse> {
  const result = await requireAuthAndScope(request);
  if (isAuthError(result)) return result;
  if (result.role !== 'super_admin') {
    return NextResponse.json({ error: 'Forbidden' }, { status: 403 });
  }
  return result;
}
```

Doc comment must state: (a) this is the port of the old global-operator
`requireAdmin`, and `requireOrgWideAccess` is NOT its equivalent — `owner` is
the franchise-owner shape and must not pass; (b) routes behind this guard may
run queries with no org filter (`listAllJobs`, `getApiUsageSummary`) — that is
inherited operator-console behaviour, acceptable ONLY behind this guard, and
any route loosened to `requireOrgWideAccess` later must gain org scoping in the
same change.

Known, accepted behaviour change: `requireAuthAndScope` includes the per-tool
`requireRole(supabase, 'outreach', 'viewer')` check, so an operator now also
needs an `outreach` role row. The old guard didn't require that. Do not
special-case around it; note it in SUMMARY.md.

### 2. Page-callable guard, same file

```ts
export async function requireAuthAndScopeForPage(): Promise<AuthContext> {
  const supabase = await createServerClientFromCookies();
  const requested = await getRequestedLocationIdFromCookies();
  const result = await resolveScope(supabase, requested);
  if (!result.ok) redirect('/not-authorized');
  return result.context;
}
```

(`redirect` from `next/navigation`; it throws, so the return type is honest.)
Fail closed: any `!result.ok` — 401, 403, or 500 — redirects. Log the 500 case
via the module's existing `log.error` before redirecting so an infrastructure
failure is distinguishable from a refusal in the logs. Doc comment: this is THE
guard for Server Component pages; pages must not hand-roll scope resolution,
and every Prisma query in a page must filter by the returned
`organizationId`/`locationId` exactly as API routes do.

Outreach is on Next 14 — check whether `next/navigation`'s `redirect` import
is clean in this app (it is used by App Router pages already; follow whatever
`app/(redesign)` pages do today if any calls exist).

### 3. Guard swap across all ten admin route files

Replace `import { requireAdmin, isAdminError } from '@/lib/admin-auth'` with
`import { requireSuperAdmin, isAuthError } from '@/lib/api-auth'`, and each
`const authResult = await requireAdmin(); if (isAdminError(authResult))` with
the new pair. Handlers currently take no `request` in some cases (`users`,
`jobs` GET use `NextRequest` inconsistently) — add the parameter where needed;
Next passes it.

Per-file disposition:

- **`jobs/route.ts`, `api-usage/route.ts`** — guard swap only; bodies are live.
- **`businesses/[businessId]/enrich/route.ts`** — guard swap; verify the body
  against live models. If it references dead models/fields, park it (below).
- **`users/route.ts`** — guard swap + rewrite the GET against `public.profiles`
  via the platform client (the guard already gives you `supabase`? No — it
  returns context only. Create the client with `createServerClientFromCookies()`
  inside the handler, or extend nothing — keep it simple). Select
  `id, name, email, role, location_id, disabled_at`; join location name if the
  admin/users page renders it — adapt the response shape to what
  `app/(redesign)/admin/users/` actually consumes, changing the page only if
  strictly necessary to keep it rendering. Prisma must not be used here —
  `profiles` is a spine table and spine tables are never modelled in the
  module's ORM (AGENTS.md, Database conventions).
- **The five territory-path files** (`territories/route.ts`,
  `territories/[id]/route.ts`, `territories/[id]/businesses/route.ts`,
  `territories/[id]/businesses/[businessId]/route.ts`,
  `territories/[id]/pipeline/discover/route.ts`,
  `territories/[id]/pipeline/enrich/route.ts` — six files, five paths) —
  guard swap, then **park each handler whose body depends on a dead model**:
  after the guard passes, return
  `NextResponse.json({ error: 'Territory administration is being reported onto platform locations (LYS-493 parked; see LYS-391)' }, { status: 501 })`
  and remove the dead code below it (delete the body, not comment it out).
  If a specific handler in those files is fully live (e.g.
  `territories/[id]/businesses/[businessId]` PATCH via
  `getBusinessDetailById`/`updateBusinessAdminFields` may be), keep it working
  — park per-handler, not per-file. Remove now-unused dead functions from
  `lib/admin-db.ts` ONLY if nothing else imports them (grep first); otherwise
  leave admin-db untouched and note it.
- Delete nothing else. `lib/admin-auth.ts` no longer exists — there is nothing
  to delete there.

### 4. AGENTS.md corrections (`apps/outreach/AGENTS.md`)

- "Adding a new admin API route": replace the `requireOrgWideAccess`
  equivalence claim. New guidance: operator-only routes (pipeline control,
  spend, cross-org reads) use `requireSuperAdmin`; org-wide-but-tenant routes
  use `requireOrgWideAccess` AND must org-scope every query; state plainly that
  the two are not interchangeable and why (`owner` = franchise owner).
- "Adding a new tenant-scoped API route" — unchanged.
- "Adding a new tenant-facing screen": add the page-side rule — Server
  Component pages call `requireAuthAndScopeForPage()` and filter Prisma by the
  returned context; never resolve scope by hand in a page.
- If AGENTS.md elsewhere says server components "fetch directly via Prisma"
  with no auth mention, amend to reference the page guard.

### 5. Tests (`apps/outreach/tests/lib/api-auth.test.ts` + new file if cleaner)

Use the existing fake-client `seed`/`makeClient` pattern. Required cases:

- `requireSuperAdmin`: super_admin passes and receives full context;
  **`owner` → 403** (this is the audit's headline case — a franchise owner
  must not reach operator routes); `admin` → 403; `staff` → 403; no session →
  401.
- `requireAuthAndScopeForPage`: valid caller returns context (org + location
  resolved identically to `resolveScope` — reuse a case from the existing
  suite); failed scope triggers redirect — assert the `NEXT_REDIRECT` throw
  from `next/navigation`, or mock `redirect` and assert it was called with
  `/not-authorized` and that nothing was returned.
- `users` route: if a route-level test fits the existing `tests/api/*`
  patterns cheaply, add one asserting an `owner` gets 403 and a `super_admin`
  gets a profile list; otherwise cover the shape at the unit level and say so.

## Definition of done

- [ ] `requireSuperAdmin` exists, documented as above; all ten admin route
      files import guards from `@/lib/api-auth` only
- [ ] A franchise `owner` receives 403 from every `/api/admin/*` route
      (proven by the unit tests)
- [ ] `requireAuthAndScopeForPage` exported, fails closed via redirect, tested
- [ ] `users` GET works against `public.profiles`, super_admin-only, no Prisma
- [ ] Dead-model handlers parked with 501 per above; live handlers still work;
      final live/parked split per handler recorded in SUMMARY.md
- [ ] AGENTS.md corrected (all points in §4)
- [ ] `npx tsc --noEmit` in `apps/outreach`: **zero errors in any file this
      task touches**, and the total error count is strictly lower than on the
      base commit (record both counts in SUMMARY.md)
- [ ] `pnpm --filter @betterblend/outreach test` green (312 existing + new)
- [ ] `./gates.sh` passes at the repo root — note it now runs the test suite
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, both tsc
      counts, live/parked table, assumptions beyond this spec, drafted
      share-with-client message
- [ ] STOP at the branch. Do not merge, do not push, do not deploy.

## Constraints

- Complete in a single pass; resolve ambiguity conservatively and record it in
  SUMMARY.md.
- Minimal diff. Do not port any pages in this task — the page guard is the
  deliverable, its consumers come later. Do not touch middleware, the
  engagement/email code (`lib/gmail-auth.ts` etc. — blocked on LYS-484), or
  anything under `supabase/`.
- **Never accept Prisma's P4002 fix** (adding `"public"` to the datasource
  schemas — it would propose dropping the platform spine). You should need no
  Prisma command beyond the `postinstall` generate that `pnpm install` runs.
- Do not model spine tables (`profiles`, `organizations`, `locations`) in
  Prisma. The `users` rewrite goes through the Supabase platform client.
- Do not weaken or delete an existing test. If one genuinely conflicts, stop
  and write it up in SUMMARY.md.
- If gates fail: fix from the output, retry ONCE, then stop and write it up.
- When done:
  `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/outreach-admin-guards finished`
  (or `gates-failed`). Commit your work BEFORE announcing — an announce with
  an empty branch is a failed hand-off.

## Canonical examples

- `apps/outreach/lib/api-auth.ts` — `requireOrgWideAccess` is the exact shape
  for `requireSuperAdmin` (wrap `requireAuthAndScope`, narrow, 403). The
  module header's IDOR-guard commentary is the documentation style to match.
- `apps/outreach/tests/lib/api-auth.test.ts` — fake client, `seed()` helper,
  role-per-case structure. Extend it; don't invent a parallel harness.
- `apps/outreach/app/api/today/queue/route.ts` — the tenant-route pattern
  AGENTS.md points at, for contrast in the docs edit.
- Old `requireAdmin` for reference: `git show 1047f60^:apps/outreach/lib/admin-auth.ts`.

## Assumptions (made by the spec-writer — review these first)

1. Operator = `role === 'super_admin'` exactly. `admin` is a per-org role a
   franchise HQ user can hold, so it is excluded from operator routes. If
   Lysten operators turn out to hold `admin` in production, the fix is a data
   change (grant super_admin), not a guard change.
2. Territory-dependent handlers are parked (501), not rewritten onto
   locations — that rewrite is engine-rebuild work (LYS-391 adjacent) and a
   mechanical translation here would invent semantics. They crash with 500
   today, so 501-with-explanation loses nothing.
3. The page guard redirects to `/not-authorized` for every failure class
   rather than distinguishing 401 (login redirect) — middleware already
   bounces sessionless visitors to the shell login, so the page guard's 401
   arm is a defence-in-depth backstop, not the primary path.
4. `users` response shape follows what the admin/users page consumes, not the
   old NextAuth shape — the page is the only known consumer.
5. The extra tool-role requirement on operators (see §1) is accepted rather
   than bypassed, because bypassing would give `requireSuperAdmin` a different
   authentication path than every other guard in the file.
