# Spec: betterblend / svg-matcher-auth-bypass

- Linear issue: https://linear.app/lysten/issue/LYS-482/middleware-matcher-skips-the-auth-gate-for-any-path-containing-svg
- Repo: ~/code/betterblend/platform · module: apps/shell + apps/launch · tier: A
- Routing: clarity=high blast=high failure-cost=med → T2
- Branch: agent/betterblend-svg-matcher-auth-bypass
- Base: origin/main @ 35cefd1

## Task

`apps/shell/middleware.ts` and `apps/launch/src/middleware.ts` both carry:

```ts
matcher: ["/((?!_next/static|_next/image|favicon.ico|.*\\.svg).*)"]
```

The negative lookahead is evaluated at exactly one position — immediately after
the leading `/` — so every alternative inside it is anchored to the *start* of
the remaining path. `_next/static`, `_next/image` and `favicon.ico` are
therefore fine and always have been (`/a/favicon.ico` is gated today). The
`.*\.svg` clause is the only broken one: its leading `.*` lets it consume any
prefix, so it excludes any path merely *containing* `.svg`.

Verified against the compiled regex on the current pattern:

```
/dashboard              GATED
/dashboard/x.svg        skipped
/api/thing/abc.svg      skipped
/api/x.svg/send         skipped   <- not even a plausible asset path
```

A skipped path does not run `refreshPlatformSession` at all, so it reaches its
handler with no session check from middleware. Both apps are in production.
`apps/outreach` already carries the fix (PR #11) and is the canonical example.

Neither app has any test infrastructure today — no vitest, no `test` script, no
test files — so this task stands up a minimal vitest setup in each alongside the
fix. That is deliberate and in scope: the repo has no CI, `gates.sh` is the only
check that ever runs, and a matcher regression with no test is exactly how this
bug reached three apps.

## The fix, precisely

**`apps/shell/middleware.ts`** — delete the `.svg` clause outright:

```ts
matcher: ["/((?!_next/static|_next/image|favicon.ico).*)"]
```

Shell ships no `.svg` at all (no `public/` directory, no `icon.svg` in the route
tree), so the clause excluded nothing real. Per the outreach comment: an
exclusion that matches no real asset can only ever be an opening.

**`apps/launch/src/middleware.ts`** — launch *does* serve `src/app/icon.svg` at
`/icon.svg` through the route tree, so replace the clause with an exactly-pinned
one rather than deleting it:

```ts
matcher: ["/((?!_next/static|_next/image|favicon.ico|icon\\.svg$).*)"]
```

`icon\.svg$` is anchored at both ends — start by the lookahead's fixed position,
end by the `$` — so it excludes the single path `/icon.svg` and nothing else.

Both patterns are verified: with them, `/dashboard/x.svg`, `/api/x.svg/send` and
`/api/thing/abc.svg` are all gated, while `/_next/static/a.js`, `/favicon.ico`
and (launch only) `/icon.svg` still skip.

Do **not** use the `(?!.*\.svg$)` form the issue floats as an option. It is
better than today but still wrong: it ungates any path *ending* in `.svg`, which
includes a dynamic route like `/api/thing/[id]` reached with `id = "x.svg"`.

Add a comment at each matcher explaining the anchoring, modelled on the one in
`apps/outreach/middleware.ts`, so the next copy does not reintroduce it.

## Definition of done

- [ ] Both matchers gate paths containing `.svg` mid-path
- [ ] `/icon.svg` still skips the gate in launch; `/favicon.ico` and
      `/_next/*` still skip in both
- [ ] A matcher regression test in each app, run by `vitest`, asserting the
      gated and skipped cases above against `config.matcher[0]` — no running
      server needed
- [ ] Minimal vitest set up in each app: a `vitest.config.ts` and a
      `"test": "vitest run"` script in each `package.json`, plus `vitest` as a
      devDependency
- [ ] Comment at each matcher explaining the anchoring
- [ ] `pnpm --filter @betterblend/shell test` and
      `pnpm --filter @betterblend/launch test` both green
- [ ] `./gates.sh` passes in the worktree, run from the repo root
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, assumptions
      encountered beyond this spec, and a drafted share-with-client message
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.

## Standing up vitest in the two apps

Copy the shape from `apps/outreach/vitest.config.ts`, but keep it minimal —
these two tests need no jsdom, no React plugin, no setup file. A node-environment
vitest config and a single test file per app is the whole footprint. Match each
app's existing path alias (`@/*`) so the test can `import { config } from
'@/middleware'` the way the outreach test does; launch's source root is
`src/`, shell's is the app directory — check each app's `tsconfig.json` rather
than assuming they agree.

Pin `vitest` to the version already in the workspace (`^4.0.18`, per
`apps/outreach/package.json`) so pnpm resolves one copy.

Placement: `apps/shell/tests/middleware.test.ts` and
`apps/launch/tests/middleware.test.ts` (launch's test directory at the package
root, not inside `src/`, matching outreach's `tests/` convention).

**The root `test` turbo task and `gates.sh` wiring are being changed on a
separate branch (`agent/betterblend-gates-run-tests`) and are NOT yours.** Do
not edit root `turbo.json`, root `package.json`, or `gates.sh`. Adding the
per-app `test` scripts is all that is needed from you; the two apps join the
gate automatically once that branch merges. If `./gates.sh` does not appear to
run your new tests, that is expected on this base — verify them with the two
`pnpm --filter ... test` commands instead.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the
  conservative judgment call and record it in `.agent/SUMMARY.md`.
- Follow AGENTS.md. Minimal diff: touch nothing unrelated to the task.
- Do not modify `apps/outreach/` — it is already fixed and is the reference.
- Do not change either app's auth logic, `PUBLIC_PATHS`, or redirect behaviour.
  This ticket is the matcher and its tests, nothing else. If gating a previously
  skipped path looks like it would break a real asset, say so in SUMMARY.md
  rather than widening the exclusion.
- While you are in there, grep both apps for any other unanchored extension
  exclusion in a matcher (the tell is `.*\.` inside a lookahead) and report what
  you find in SUMMARY.md. Fix only if it is the same defect in the same two
  files; anything else is a finding, not scope.
- If gates fail: fix using the failure output, retry ONCE. If still failing,
  stop and write what you tried and the remaining failure to `.agent/SUMMARY.md`.
- When done, run:
  `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/svg-matcher-auth-bypass finished`
  (or `gates-failed`).

## Canonical examples

- `apps/outreach/middleware.ts` — the matcher comment to model yours on. It
  states why each entry must be anchored to where it can actually appear and
  names the concrete failure (`/api/blast/<id>.svg/send`).
- `apps/outreach/tests/middleware.test.ts` — the canonical version of this exact
  test. It compiles the matcher with `new RegExp(\`^${config.matcher[0]}$\`)`
  and splits cases into gated / still-gated-despite-extension / build-asset
  groups. Reuse its structure and its reasoning comments; adapt the paths to
  each app's real routes.
- `apps/outreach/vitest.config.ts` — config shape, stripped of the jsdom and
  React bits these two do not need.

## Assumptions (made by the spec-writer — review these first)

1. The issue offers "anchor it, or drop the `.svg` clause entirely" without
   choosing → chose drop-in-shell / pin-exactly-in-launch, split by whether the
   app actually serves an `.svg`. Shell has none, so any clause is pure risk;
   launch has `src/app/icon.svg`, so `icon\.svg$` keeps it serving while closing
   the hole. Both patterns were verified against the compiled regex before
   specing.
2. The issue's suggested `(?!.*\.svg$)` form was rejected → it still ungates any
   path ending in `.svg`, which a dynamic route segment can produce. Recorded
   here because it is the form the ticket names and a reviewer may expect it.
3. Neither app has test infrastructure, and the issue requires a test in each →
   chose to stand up minimal vitest in both rather than putting cross-app
   imports in outreach's suite. Confirmed with Zach before dispatch.
4. Test placement and vitest version were unspecified → chose `tests/` at each
   package root and `vitest@^4.0.18` to match the one already in the workspace,
   so pnpm resolves a single copy.
5. Whether to also anchor `favicon.ico` → chose no. It is already start-anchored
   by the lookahead's fixed position (`/a/favicon.ico` is gated today, verified),
   so changing it would be churn with no security effect.
