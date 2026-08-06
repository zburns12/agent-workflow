# Spec: betterblend / next15-hub-upgrade

- Linear issue: https://linear.app/lysten/issue/LYS-448
- Repo: ~/code/betterblend/platform · module: apps/hub · tier: A
- Routing: clarity=med blast=high failure-cost=high → T3
- Branch: agent/betterblend-next15-hub-upgrade
- Base: `origin/main` @ `83042b6`

## Task

`apps/hub` — the **Library** module — is pinned at `next 14.2.35` + React 18 while
every other app in this monorepo is on Next 15 + React 19. Roughly 28 Dependabot
advisories apply to it, and **every advisory's patched floor is in the 15.5.x
line**, so there is no fix inside v14. Upgrade it to `next >= 15.5.16` and React 19.

`apps/hub` is Tier A with **live client users** on `bb-hub.lysten.dev`. It is also
the app that has now shipped *two* separate empty-list bugs — LYS-429
(cross-schema PostgREST embeds) and LYS-445 (identity re-key dropped profiles) —
both of which **passed lint, typecheck, and build** and were only visible to a
real non-privileged user. Assume this upgrade carries the same class of risk.

Use the **`vercel:next-upgrade` skill**. It follows the official migration guides
and runs the codemods rather than hand-editing. Invoke it before you start
changing files.

## Scope boundary — read this twice

**`apps/hub` ONLY.** Do **not** touch `apps/outreach`, which is also on 14.2.35.
Its upgrade was deliberately split out to LYS-472 and deferred: it is not
deployed, and it is the subtree fork slated for greenfield replacement. Changing
it here re-widens exactly the blast radius that split was meant to reduce.

Shared workspace packages (`packages/auth`, `packages/ui`) are consumed by
`apps/launch` and `apps/shell`, which are **already on Next 15 / React 19**. If a
change to a shared package appears necessary, that is a signal to stop and write
it up rather than push it through — it means the upgrade is reaching outside its
module. Small, additive, backward-compatible changes are acceptable if you
explain why in `.agent/SUMMARY.md`; anything that alters existing shared
behaviour is not.

## Definition of done

- [ ] `apps/hub/package.json` on `next >= 15.5.16`, `react` / `react-dom` 19,
      with `eslint-config-next`, `@types/react`, `@types/react-dom` moved to
      matching majors. `@types/node` may need bumping off `^20`.
- [ ] **Async request APIs migrated.** In Next 15 `cookies()`, `headers()`,
      `params`, and `searchParams` are async. Nine files under `apps/hub/src`
      reference these surfaces — find them with
      `grep -rlE 'cookies\(\)|headers\(\)|params|searchParams' apps/hub/src`.
      Do not assume the codemod caught every one; verify each by reading it.
- [ ] **Caching default changes handled.** Next 15 makes `fetch` uncached by
      default and route handlers dynamic by default — the reverse of 14. Any
      place that silently relied on the old defaults must be made explicit.
      Call out in `.agent/SUMMARY.md` every spot where you changed or
      deliberately kept caching behaviour; this is the most likely source of a
      bug that no gate can see.
- [ ] `@supabase/ssr` cookie handling still correct under async cookies. This is
      the auth path for a live client app — if sessions break, every user is
      locked out. Read `packages/auth`'s `/middleware` and `/next` exports to
      confirm the contract still holds from `apps/hub`'s side.
- [ ] `./gates.sh` passes at the repo root.
- [ ] **A real production build succeeds:** `pnpm --filter @betterblend/hub build`.
      Gates are lint + typecheck only and do **not** build. A green gate run with
      a broken build is a false pass.
- [ ] `.agent/SUMMARY.md` written: what changed, gate + build results,
      assumptions beyond this spec, every caching/behavioural decision, and a
      drafted share-with-client message.
- [ ] **Do NOT attempt the client-user verification.** LYS-448's done-list
      requires checking document lists, folder counts, announcements, and RAG
      search as a real non-privileged user against a preview deploy. You cannot
      deploy and must not query a hosted database. Instead, write a
      **verification checklist** in `.agent/SUMMARY.md` naming each surface you
      touched that needs human eyes, and why. The orchestrator runs that
      checkpoint.
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.
- [ ] Final step, after everything above: **commit your work to the branch**, then
      run `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/next15-hub-upgrade finished`
      (or `gates-failed` if gates are still red after your one retry). A branch
      with uncommitted work is not done — there would be nothing to push. "Stop
      at the branch" is satisfied by committing and stopping, not by leaving the
      work in the working tree.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the
  conservative judgment call and record it in `.agent/SUMMARY.md`.
- Follow AGENTS.md. Minimal diff beyond what the upgrade genuinely requires:
  this is a version migration, **not** a refactor. Do not reformat, do not
  rename, do not "improve" code you are already touching. A large diff here is
  a review hazard on a Tier-A app, and LYS-424 will move every one of these
  files shortly.
- **Do NOT use supabase-js resource embeds across schemas** (`library` → `public`).
  They fail with PGRST200 at runtime while typechecking and building clean —
  this is exactly how LYS-429 shipped a broken read layer. Use the batched
  `fetchSpineByIds` pattern in `apps/hub/src/lib/spine.ts`.
- Do NOT instantiate a Supabase client directly in app code — use the
  `@betterblend/auth` exports so cookie handling and RLS-scoped access stay
  consistent.
- Do NOT add a test runner or test files — that gap is deliberate.
- Dependency changes are the point of this task, but **flag every one beyond the
  Next/React set** prominently in the commit message and summary.
- Do NOT run any `supabase` command against a hosted project, and do not open a
  database connection.
- If gates or the build fail: fix using the failure output, retry ONCE. If still
  failing, stop and write what you tried and the remaining failure to
  `.agent/SUMMARY.md`. A partially-migrated app left on the branch with an
  honest summary is a far better outcome than a forced green.

## Canonical examples

- `apps/launch/package.json` and `apps/shell/package.json` — both already on
  Next 15 / React 19 in this monorepo. Match their dependency shape and version
  ranges rather than inventing your own.
- `apps/launch/src/lib/supabase/server.ts` — the Next 15-compatible Supabase
  server client in this repo. The reference for how async `cookies()` is handled
  here.
- `apps/hub/src/lib/spine.ts` (`fetchSpineByIds`) — the mandatory cross-schema
  read pattern. Preserve it exactly; do not let a codemod or refactor disturb it.

## Assumptions (made by the spec-writer — review these first)

1. **Scope narrowed to `apps/hub`.** LYS-448 named both `apps/hub` and
   `apps/outreach` and required confirming outreach was worth doing before
   dispatch. Zach confirmed on 2026-08-05 that outreach is **not deployed** and
   is slated for greenfield replacement. → Split to LYS-472 and deferred.
2. **`sharp` / LYS-446 coordination is a no-op today.** LYS-448 warns about
   reconciling a `sharp` override at `^0.35.0`. There is no `pnpm.overrides`
   block in the root `package.json` and `apps/hub` has no direct `sharp`
   dependency, so there is nothing to reconcile yet. → Left alone; if the Next 15
   image pipeline pulls a different `sharp`, record it rather than pinning.
3. **Target `>= 15.5.16`, not the newest possible Next.** The advisories' patched
   floor is 15.5.x, and `apps/launch` / `apps/shell` sit on 15.1.x. → Chose the
   advisory floor to close the alerts while staying close to the rest of the
   monorepo. Do not jump to Next 16.
4. **Client-user verification is an orchestrator checkpoint, not worker work.**
   LYS-448's done-list needs a preview deploy and a real non-privileged session.
   Workers are push- and deploy-denied by design. → Worker produces the
   checklist; the checkpoint runs after the branch is pushed and Vercel builds a
   preview.
5. **No rebase against LYS-424.** The rename is deliberately sequenced *after*
   this upgrade for exactly this reason. → Nothing to coordinate; this branch
   bases cleanly on `main`.
