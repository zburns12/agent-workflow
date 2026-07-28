# SUMMARY — LYS-416: subtree-fork outreach-saas → apps/outreach

**Status:** ✅ Complete. Gates green (lint + typecheck). Stopped at the branch —
no merge/push/deploy.

**Branch:** `agent/betterblend-outreach-fork`
**Follow-up commit:** `d66eec6` (on top of the two subtree commits `b34df0f`
merge / `84b36a5` squash).

---

## What changed

1. **Imported the app via `git subtree add --squash`.**
   - Temp remote `outreach-src` → `~/code/outreach-saas`, fetched `main`
     (@ `47f2abe`), `git subtree add --prefix=apps/outreach outreach-src main
     --squash`, then removed the temp remote. The old repo stays intact as the
     read-only history archive; squash keeps monorepo history to a single
     `Squashed 'apps/outreach/' content` commit.
   - `apps/outreach/` now holds the full app (Next 14 / React 18 — same tier as
     `apps/hub`), including `prisma/schema.prisma` and the clean baseline
     migration `prisma/migrations/20260721115342_initial_baseline` — **verified
     present, not modified** (re-spine is LYS-411).

2. **Renamed the package** `smoothie-outreach-app` → `@betterblend/outreach`
   in `apps/outreach/package.json`. It is now picked up by the root `apps/*`
   pnpm-workspace glob and `turbo run` fans out to it. Verified with
   `turbo run lint --filter=@betterblend/outreach` (task runs, warnings only).

3. **⚠️ Lockfile / dependency delta (forces full review).**
   `pnpm install` at the repo root regenerated `pnpm-lock.yaml`
   (+3639 lines). This is a **dependency change** — the whole outreach
   dependency tree (+849 packages resolved into the store) is new to the
   monorepo lockfile. No dependencies were *added by me* beyond what the
   subtree import itself brought in; the delta is entirely outreach's existing
   `package.json` deps (Next 14, next-auth v5 beta, Prisma 6, @anthropic-ai/sdk,
   tiptap, leaflet/react-leaflet, googleapis, cheerio, axios, zod, vitest +
   testing-library, etc.). `apps/outreach` keeps its own `postinstall: prisma
   generate`, which ran cleanly during install (Prisma Client v6.19.3
   generated, no DB connection required).

4. **Removed dead SaaS surface (kept gates green):**
   - `apps/outreach/app/api/tenant/route.ts` — removed.
   - `apps/outreach/app/api/admin/tenants/route.ts` — removed.
   Both are only referenced by **runtime string `fetch()`** (not module
   imports), so removal produces no dangling imports and gates stay green.
   The runtime callers were deliberately **left in place** (see below).

---

## SaaS-surface audit: removed vs left (and why)

| Surface | Action | Why |
|---|---|---|
| `app/api/tenant/route.ts` | **Removed** | Tenant CRUD endpoint — dead SaaS surface per spec. Only reached via `fetch('/api/tenant')` string, so no compile break. |
| `app/api/admin/tenants/route.ts` | **Removed** | Admin tenant listing — same rationale. Reached via `fetch('/api/admin/tenants')` strings. |
| `components/TenantProvider.tsx` (calls `/api/tenant`) | **Left** | Client component wired through the app's provider tree. Removing it would ripple into layout/consumers → non-minimal diff and risk of red gates. It's part of the tenant→Org model that **LYS-412** owns. Left dangling at runtime (app isn't functional yet — no Hub auth). |
| `app/admin/territories/new/page.tsx` & `app/admin/territories/[id]/page.tsx` (call `/api/admin/tenants`) | **Left** | Same reasoning — string `fetch` to a now-removed route. These are territory-admin pages, not pure SaaS onboarding; untangling the tenant dependency belongs to LYS-412. |
| signup / onboarding / billing / register / pricing / checkout routes | **None found** | Grep found no such routes. `app/api/unsubscribe` is legit email functionality (not billing) and was left. |

**Net:** only the two route handlers named in the spec were removed. Everything
tenant-model-adjacent (providers, admin pages that fetch those routes) was left
for **LYS-412** to re-parent, exactly as the spec's conservative framing
directed. These leave known **runtime** 404s against the removed endpoints — not
gate failures — acceptable because the app is not user-facing until LYS-412.

---

## Gate results

`./gates.sh` from the worktree root
(`~/code/.worktrees/betterblend/outreach-fork`):

```
── gate: lint ──       PASS
── gate: typecheck ──  PASS
```

- `lint` = `turbo run lint` → `@betterblend/outreach:lint` runs (next lint;
  only pre-existing `@typescript-eslint/no-explicit-any` **warnings**, which do
  not fail `next lint`).
- `typecheck` = `turbo run typecheck` → outreach has **no `typecheck` script**
  (same as `apps/hub`); turbo skips it there by design. Per spec, **not**
  "fixed" by adding one.
- No `test` gate is configured in `gates.sh`; outreach ships a `vitest` `test`
  script + testing-library devDeps, but turbo has no `test` task so it never
  runs at the root. Left as-is (adding a test runner is out of scope / a
  deliberate repo gap).

Gates passed on the **first** run after import and again after the SaaS
removal — no retry was needed.

---

## Assumptions & judgment calls (beyond the spec's own list)

- **Left `apps/outreach/package-lock.json`, `vercel.json`, and the app's own
  `gates.sh`/`review.sh` in place.** They came across with the subtree. pnpm
  ignores the stale npm lockfile; deleting them is outside a minimal fork diff
  and risks nothing by staying. Flag for later cleanup if desired.
- **Did not touch root `turbo.json` or `pnpm-workspace.yaml`.** The `apps/*`
  glob and the existing task graph (build/dev/lint/typecheck/clean) already
  cover the new app with zero root-config edits — confirmed by turbo picking it
  up. Minimal-diff constraint honored.
- **Kept outreach's own `tsconfig.json`** (did not adopt `@betterblend/config`).
  Typecheck is a no-op for outreach anyway; changing it was neither required nor
  lower-risk.
- **Did not touch auth** (`app/login`, `app/api/auth/[...nextauth]`,
  `middleware.ts`) — reserved for LYS-412.
- **Did not register the launcher** (`packages/auth/src/roles.ts` `TOOLS`,
  `apps/shell/app/page.tsx` `TOOL_META`) — reserved for a later mount ticket.
- `.agent/` and `.claude/` worker artifacts were **not committed** (kept out of
  the branch history).

---

## Draft share-with-Zach summary

> **Outreach is now in the platform monorepo.** I forked the standalone
> `outreach-saas` repo into `apps/outreach/` via `git subtree --squash` (old
> repo preserved as the history archive), renamed it to `@betterblend/outreach`,
> and wired it into pnpm/turbo — it now lints and typechecks from the repo root
> alongside shell/launch/hub, gates green. The Prisma clean-baseline migration
> came across untouched.
>
> This was intentionally just the **mechanical fork** (LYS-416 / the "condemned
> skeleton, ported not rewritten" step). I removed the two clearly-dead tenant
> SaaS endpoints but deliberately deferred the real work:
> - **LYS-411** — schema re-spine (Prisma schema left exactly as-is).
> - **LYS-412** — auth/scope re-parent: the app still runs its own NextAuth, and
>   the tenant→Org model (TenantProvider + territory-admin pages that call the
>   removed endpoints) is left intact for that ticket to restructure. Until then
>   the app is not user-facing and is **not** registered in the launcher.
>
> **Heads-up for review:** this regenerated the root `pnpm-lock.yaml` (outreach's
> whole dependency tree is new to the monorepo lockfile), so it'll trip the
> full-review gate — that's expected for a fork of this size.

---

## Hard stop honored

No merge, no push, no rebase, no deploy, no launcher registration. Work ends at
the branch `agent/betterblend-outreach-fork`.
