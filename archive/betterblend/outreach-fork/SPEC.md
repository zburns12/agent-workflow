# Spec: betterblend / outreach-fork

- Linear issue: https://linear.app/lysten/issue/LYS-416
- Repo: ~/code/betterblend/platform · module: apps/outreach (you will create it) · tier: A
- Routing: clarity=med blast=high failure-cost=med → T3 (Opus) + Codex review at review time
- Branch: agent/betterblend-outreach-fork
- Parent epic: LYS-410 · Blocks: LYS-411 (schema re-spine waits on this)

## Task

Bring the standalone outreach app into the Better Blend platform monorepo as a
working pnpm/turbo workspace, and nothing more. Today `apps/outreach/` is an
empty directory; the app, its clean baseline migration
(`prisma/migrations/20260721115342_initial_baseline`), and all its craft live
only in `~/code/outreach-saas` (package name `smoothie-outreach-app`, Next 14 /
React 18 — the same versions as `apps/hub`). Import that repo at its `main`
branch into `apps/outreach/` via `git subtree`, wire it into the monorepo so it
lints and typechecks from the repo root alongside the other apps, and remove
only the clearly-dead SaaS surface. This is the mechanical fork step from the
epic (LYS-410) — the "condemned skeleton, ported not rewritten" pass. It is
**explicitly not** the schema re-spine (LYS-411) or the auth/scope re-parent
(LYS-412); do not do either here. The reference docs
`outreach-greenfield-target-architecture.md` and `AUDIT.md` are already
committed at the monorepo root — read them for context but do not act on their
target-model changes in this task.

## Definition of done

- [ ] `apps/outreach/` contains the outreach app, imported from
      `~/code/outreach-saas` @ `main` via `git subtree add --squash`
      (the old repo stays intact as the history archive — squash keeps monorepo
      history clean). Use a temporary remote (e.g. `git remote add outreach-src
      ~/code/outreach-saas`), fetch, subtree-add with `--prefix=apps/outreach`,
      then remove the temp remote.
- [ ] The imported package.json `name` is `@betterblend/outreach`. The package
      is picked up by the root `apps/*` pnpm workspace glob and `turbo run`
      fans out to it.
- [ ] `pnpm install` run at the repo root so the root `pnpm-lock.yaml` resolves
      outreach's dependencies. (This changes the lockfile — call it out
      prominently in SUMMARY; dependency changes force full review.)
- [ ] The clean baseline migration and `prisma/schema.prisma` came across intact
      under `apps/outreach/prisma/` (verify the file exists; do NOT modify it —
      the re-spine is LYS-411).
- [ ] Dead SaaS surface removed **only where removal keeps gates green**:
      `app/api/tenant`, `app/api/admin/tenants`, and any signup/onboarding/
      billing routes. If removing a piece creates dangling imports/type errors
      that can't be cleaned within a minimal diff, LEAVE it in place and list it
      in SUMMARY for LYS-412 to handle. Do not chase tenant→Org restructuring
      here — that's LYS-412.
- [ ] `./gates.sh` passes in the worktree, run from the repo root
      (`~/code/.worktrees/betterblend/outreach-fork`). That is `pnpm lint` +
      `pnpm typecheck`. Note: outreach's package.json has a `lint` script but no
      `typecheck` script — turbo will skip typecheck for it exactly as it does
      for `apps/hub`; that is expected, do not add a typecheck script to "fix" it.
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, the lockfile/
      dependency delta called out, every SaaS-surface piece you removed vs left
      (and why), any assumptions encountered beyond this spec, and — since this
      is Tier-A client work — a drafted share-with-Zach summary of what the fork
      did and what's deliberately deferred to LYS-411/412.
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy, do
      not touch the launcher registration.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the
  conservative judgment call and record it in `.agent/SUMMARY.md`.
- Follow the monorepo AGENTS.md (`~/code/betterblend/platform/AGENTS.md`).
  Minimal diff: touch nothing outside `apps/outreach/`, the root `pnpm-lock.yaml`,
  and (only if genuinely required for the workspace to resolve) root
  `pnpm-workspace.yaml` / `turbo.json`. If you must touch a root config, justify
  it in SUMMARY.
- Do NOT register the tool in the launcher: leave `packages/auth/src/roles.ts`
  (`TOOLS`) and `apps/shell/app/page.tsx` (`TOOL_META`) untouched. Outreach is
  not user-facing yet; wiring it into the launcher is a later ticket.
- Do NOT rewire auth. The app keeps its own NextAuth (`app/login`,
  `app/api/auth/[...nextauth]`, `middleware.ts`) for now — the Hub-claim adapter
  is LYS-412. Do not touch auth/session code.
- Do NOT modify `prisma/schema.prisma` or the baseline migration — the re-spine
  is LYS-411.
- Adopting the `@betterblend/config` tsconfig preset is NOT required; keeping
  outreach's own tsconfig is fine and lower-risk. Only change it if typecheck
  demands it, and say so in SUMMARY.
- Do NOT add new dependencies beyond what the subtree import brings. If you must,
  flag it prominently in the commit message and SUMMARY.
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop
  and write what you tried and the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `~/code/betterblend/platform/apps/hub/` — the closest sibling: also Next 14 /
  React 18, also has no `typecheck` script. Imitate how it sits in the workspace
  (package.json `name` `@betterblend/hub`, workspace deps, how turbo treats it).
- `~/code/betterblend/platform/AGENTS.md` §"Adding a new tool to the platform" —
  the workspace-wiring shape (package naming, `@betterblend/config` availability,
  workspace globs). Note: you are importing an existing app, not scaffolding a
  fresh one, and you are deliberately skipping the launcher-registration steps.
- `~/code/betterblend/platform/pnpm-workspace.yaml` / `turbo.json` — confirm the
  `apps/*` glob and task graph already cover a new app dir without edits.

## Assumptions (made by the spec-writer — review these first)

1. Fork mechanism = `git subtree add --squash` from local `~/code/outreach-saas`
   @ `main` → chose squash because the old repo is preserved read-only as the
   history archive (per LYS-410), so importing full history would only pollute
   the monorepo log. If you want full history instead, that's a one-flag change.
2. SaaS-surface deletion scoped to `app/api/tenant` + `app/api/admin/tenants`
   (the only matches found) and gated on "removal keeps gates green" → chose
   conservative because the audit says the SaaS surface "barely exists," and
   tenant→Org is LYS-412's job; over-deleting risks dangling refs and a red gate.
3. Launcher registration (`TOOLS`/`TOOL_META`) deferred → chose to skip because
   the app isn't functional post-fork (no Hub auth yet); surfacing a half-working
   tool in the launcher would be premature. Belongs with LYS-412 or a later mount.
4. Auth left as the app's own NextAuth → chose to leave because LYS-412 owns the
   Hub-claim adapter + scope re-parent; touching auth here would collide with it
   and force a broader review.
5. `apps/outreach` cwd note: because you are CREATING this package, work from the
   worktree ROOT, not `apps/outreach` (which doesn't exist until the subtree runs).
