# Spec: betterblend / outreach-auth-adapter

- Linear issue: https://linear.app/lysten/issue/LYS-412/platform-claim-auth-adapter-orglocation-scoping-greenfield-no-backfill
- Repo: `~/code/betterblend/platform` · module: `apps/outreach` · tier: **A**
- Routing: clarity=med blast=high failure-cost=high → **T3** (Opus)
- Branch: `agent/betterblend-outreach-auth-adapter` · Base: `origin/main` @ `88e4860`
- Worktree: `~/code/.worktrees/betterblend/outreach-auth-adapter` — **cwd is the repo root**, not `apps/outreach`
- Unblocked by LYS-411 (merged `88e4860`)

## Task

Retire `apps/outreach`'s self-contained NextAuth system and replace it with the platform Supabase session, then build the Org→Location scoping primitives the outreach domain needs on top of it. Today outreach authenticates users itself (`lib/auth.ts`, `[...nextauth]`, its own `User`/`Account`/`Session` tables, a Credentials bypass) and scopes every query by `tenantId` + a cookie-held `territoryId`. After this ticket, identity comes from `betterblend-platform` Supabase auth exactly as it does for Launch, and scope comes from `public.profiles` (`organization_id`, `location_id`) verified server-side on every request.

The security property being preserved is the IDOR guard in `lib/api-auth.ts`: **never trust a scope identifier that arrived from the client** — resolve it, then verify the caller actually belongs to it before any query uses it. That pattern must survive the port intact, re-targeted from `Tenant`/`Territory` to `public.organizations`/`public.locations`.

This is the auth layer only. You are **not** porting the 53 legacy call sites (see Scope boundary).

## Scope boundary — read before planning

`apps/outreach` does not currently compile. LYS-411 deleted the legacy domain models and left **408 `tsc` errors across 60 files**, deliberately; repairing them is LYS-413/414/415. This ticket inherits that posture and does not change it.

- 53 files call `requireAuthAndTenant` / `requireAdmin` / `validateTerritoryForTenant` / `requireAuthAndShop`. **35 of them are already broken** by LYS-411. The remaining 18 are legacy-surface routes (territories, campaigns, blast, business import) that LYS-413/414/415 will rebuild or delete.
- **Do not rewrite those call sites.** Build the new primitives, delete the old ones, and let the call sites stay broken. Add the ones you newly break to the handoff inventory in `.agent/SUMMARY.md`.
- Exception: `lib/rateLimit.ts` is **preserved verbatim** (orthogonal, per audit).

## Build

**1. Delete the NextAuth system**
- `lib/auth.ts`, `app/api/auth/[...nextauth]`, `app/login` + `LoginForm`, session callbacks, the Credentials bypass, and the per-tenant theming surface (`Tenant.brandColor` → `TenantProvider`).
- Remove the `next-auth` dependency from `apps/outreach/package.json`.
- Retire the parked Prisma auth block — `User`, `Account`, `Session`, `VerificationToken`, `Profile`, `enum ProfileRole` (`prisma/schema.prisma:54–135`), including `Profile.tenantId`, the `@@unique([userId, tenantId])` and the `@@index([tenantId])`. LYS-411 kept these explicitly "pending LYS-412"; this is that ticket. Ship the drop as a new additive migration — **read `apps/outreach/prisma/README.md` first**, and see the P4002 warning under Constraints.

**2. Adopt the platform session**
- Add `@betterblend/auth` to `apps/outreach` dependencies.
- `middleware.ts` → `refreshPlatformSession`, bouncing unauthenticated visitors to the shell login. Copy `apps/launch/src/middleware.ts` verbatim in structure.
- Register outreach as a tool: add `"outreach"` to `TOOLS` in `packages/auth/src/roles.ts`. **This is a shared-package change** — `Tool` is a union type and `apps/shell/app/page.tsx` declares `TOOL_META: Record<Tool, …>`, so shell will fail to compile until you add an outreach entry there too. That is expected and in scope; it is the minimum edit that keeps root `pnpm typecheck` green.

**3. Build `requireAuthAndScope`** (replacing `requireAuthAndTenant`)

Returns `{ userId, organizationId, locationId }` or a `NextResponse` error, keeping the existing `isAuthError` discriminator so the call-site shape is unchanged for LYS-413.

Order of operations matters — this is the IDOR guard:
1. Resolve the Supabase user from the request cookies. No user → 401.
2. Read the caller's `public.profiles` row by `id = user.id`. No row → 403. **`disabled_at IS NOT NULL` → 403** (soft-deleted users must not authenticate; the column exists precisely for this).
3. `organizationId` comes from `profiles.organization_id`. It is **never** read from a cookie, header, query param, or body.
4. Resolve the requested location: the caller's `profiles.location_id`, or — for org-wide roles only — an explicitly requested location.
5. **Validate location-belongs-to-org before returning it.** This is the port of `validateTerritoryForTenant`: a location id that does not belong to the caller's organization resolves to `null`, never to itself. A stale cookie from a previous scope must not silently filter queries against a foreign location.

**4. Role mapping** — `requireAdmin` → `requireOrgWideAccess` (or equivalent)
- Per-tool access gate: `requireRole(supabase, "outreach", "viewer")` from `@betterblend/auth`, matching `apps/launch/src/app/(app)/layout.tsx`.
- Org-wide scope (the "spans every location" capability): `public.profiles.role` in `('super_admin', 'admin', 'owner')`. `'staff'` is single-location. See assumption 1 — the ticket's word for this is "hq", which does not exist in either role vocabulary.

**5. Dev identity path** — solve it here, do not defer
The Credentials bypass dies with NextAuth, and there is no replacement in this repo. `apps/launch/README.md:68–73` documents the shape: a local Supabase instance needs an `auth.users` row, a matching `public.profiles` row, and a `user_roles` row for the tool, with `apps/shell` running against the same instance as the intended way in. Provide the outreach equivalent — a documented, scripted local setup (a seed SQL file plus README steps is sufficient; follow `apps/launch/supabase/local/`). **Do not resurrect a credentials bypass, and do not add a "skip auth in dev" branch to the adapter** — a dev-only bypass inside the auth path is exactly the thing that eventually ships.

## Definition of done

- [ ] No `next-auth` import remains anywhere in `apps/outreach`; the dependency is gone from its `package.json`
- [ ] The Prisma auth block is dropped via a migration that applies cleanly from scratch against a local shadow DB seeded with `prisma/spine-fixture.sql`
- [ ] `requireAuthAndScope` refuses: no session (401), no profile (403), `disabled_at` set (403), and a location id outside the caller's org (resolves `null`, never the requested id)
- [ ] Unit tests cover the four test criteria from the issue: cross-location read denied; org-wide role reads across locations; stale/invalid location claim rejected; local dev login works without production OAuth
- [ ] `"outreach"` is in `TOOLS` and `apps/shell`'s `TOOL_META` has a matching entry
- [ ] Local dev identity path is scripted and documented, and you have actually run it
- [ ] `lib/rateLimit.ts` is byte-identical to its state at `88e4860`
- [ ] `./gates.sh` passes from the **repo root** — all four gates including `outreach-schema`
- [ ] `apps/outreach/gates.sh` run once, its output captured, and the updated broken-file inventory recorded in `.agent/SUMMARY.md` as the LYS-413/414/415 handoff
- [ ] `apps/outreach/review.sh` run over your commits: 0 Critical, 0 Major; one fix cycle max, then report
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, the handoff inventory, assumptions beyond this spec
- [ ] STOP at the branch. Do not merge, do not push, do not deploy.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the conservative call and record it in `.agent/SUMMARY.md`.
- Follow `AGENTS.md`. Minimal diff: touch nothing unrelated.
- **`DATABASE_URL` points at the live `betterblend-platform` project (ref `herahfrfgdstijhduaqf`), which serves Hub, Library and Launch users right now.** Never migrate, push, or seed against it. Stand up your own local Postgres/Supabase. `prisma migrate deploy`, `db push`, `db execute`, `supabase db push` and `supabase link` are denied at the permission layer — that is deliberate.
- **⚠ Prisma `P4002`.** The outreach schema FKs into the platform spine, so any Prisma command that introspects the database fails with a cross-schema-reference error. **Never accept the resolution Prisma suggests** — adding `"public"` to the datasource's `schemas` makes Prisma believe it owns `public` and propose dropping every platform table in it. It will not look destructive; it will look like resolving drift. Use the schema-to-schema diff in `apps/outreach/prisma/README.md`. Also documented in root `AGENTS.md` → Database conventions.
- **There is no CI on this repo.** No `.github/workflows` exists. Nothing runs after you push; `./gates.sh` is the only gate that will ever execute on this change.
- **Do not verify on a Vercel preview.** Preview auth is broken for this platform — you cannot log in to one, so a preview proves nothing about an auth change. Verify locally.
- Never model spine tables in Prisma (no `organizations`/`locations`/`profiles` models). Read them through the Supabase client or raw SQL.
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop and write what you tried and the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `apps/launch/src/middleware.ts` — the platform auth gate. Copy this structure exactly.
- `apps/launch/src/app/(app)/layout.tsx` — `createServerClientFromCookies` + `requireRole`, and the redirect-on-no-role shape.
- `packages/auth/src/server.ts` — `createSupabaseServerClient`, `getUserRoles`, `requireRole`. Note it has **no** org/location helper; outreach is the first module to need one. Prefer adding it to `apps/outreach/lib/` rather than `packages/auth` (assumption 4).
- `apps/outreach/lib/api-auth.ts` @ `88e4860` — the IDOR guard being ported. Read the comment above `validateTerritoryForTenant`; it states the exact failure being defended against.
- `apps/library/supabase/platform-migrations/002_spine.sql` — authoritative spine DDL. `profiles.location_id` is nullable; `profiles.organization_id` is not; `disabled_at` is the soft-delete column.
- `apps/launch/supabase/local/` + `apps/launch/README.md:68–73` — the local dev identity shape to mirror.
- `apps/outreach/prisma/README.md` — migration authoring runbook for this module.

## Assumptions (made by the spec-writer — review these first)

1. **The issue says `requireAdmin` → "`hq`" role mapping. No `hq` role exists anywhere.** Two separate vocabularies do: `public.profiles.role` is `public.user_role` = `('super_admin','admin','owner','staff')`, and `packages/auth` types the per-tool `user_roles.role` as `('viewer','editor','admin')`. → Chose: per-tool access via `requireRole(…, "outreach", "viewer")`, and org-wide scope via `profiles.role ∈ ('super_admin','admin','owner')`. Invented no new role strings, because adding one means a DDL change to a table whose DDL is not in this repo.

2. **The issue says "multi-profile-per-user foundation carries (hq users span locations)". This is structurally impossible today.** `public.profiles.id` is the primary key and FKs `auth.users(id)` — exactly one profile per user, therefore one `organization_id` and at most one `location_id`. → Chose: model "spans locations" as a role *capability* (org-wide access, assumption 1) rather than as multiple profile rows. Genuine multi-profile support is a spine schema change, out of scope here and platform-owned. **Flagged for Zach — if he meant real multi-profile, this ticket is mis-scoped.**

3. **`public.user_roles`' DDL exists nowhere in this repo** — `002_spine.sql:12` says it lives only on the hosted project, and `apps/launch/README.md` repeats this. Its actual role domain is therefore unverifiable from source. → Chose: consume it only through `@betterblend/auth`'s existing `getUserRoles`/`requireRole`, and add no new role values. If the outreach tool needs a `user_roles` row per user to function, say so in SUMMARY.md as a provisioning step for Zach — do not invent the DDL.

4. **Where the org/location helper lives.** `packages/auth` has no org/location concept; outreach is the first module to need one. → Chose: build it in `apps/outreach/lib/` rather than `packages/auth`. Reversible, avoids committing every module to an interface derived from one use case, and keeps the shared-package diff to the one-line `TOOLS` addition. Promote it to `packages/auth` later if Library or Launch grow the same need.

5. **`app/api/tenant` and `app/api/admin/tenants` still exist.** LYS-416 left them because removing them would have broken gates then. They are tenant-world surfaces that this ticket's deletions orphan. → Chose: delete them here, since they are auth/tenancy surfaces and this is the auth/tenancy ticket. Anything domain-shaped stays for LYS-413.

6. **Scope boundary inherited, not re-decided.** Applied the same "greenfield now, gate narrowly" posture Zach set for LYS-411 on 2026-08-06: build the new thing, let legacy call sites stay broken, hand the inventory to LYS-413/414/415. Not re-litigated because the precedent is one ticket old and the alternative absorbs three tickets into this one.

7. **The 2026-07-21 comment on the issue is stale.** It describes the Tenant→Org re-parent as "now a cross-database backfill". The description was revised 2026-08-05 to delete the backfill entirely. → Chose: the description wins; there is no data migration in this ticket.

## Ambiguity rule

If anything here conflicts with `AGENTS.md`, `apps/outreach/prisma/README.md`, the target-architecture doc, or the repo's actual state: **STOP and report in `.agent/SUMMARY.md`.** Do not guess. Assumptions 1, 2 and 3 above are already-resolved judgment calls — you do not need to re-litigate them, but if you find hard evidence one is wrong, stop and say so rather than working around it.

## Deliver

Commits styled `feat(LYS-412): …`. Final step, always: write `.agent/SUMMARY.md`, then run
`~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/outreach-auth-adapter finished`
(or `… gates-failed` if the green bar is red after your one retry).
