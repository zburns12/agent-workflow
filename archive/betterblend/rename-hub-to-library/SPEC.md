# Spec: betterblend / rename-hub-to-library

- Linear issue: https://linear.app/lysten/issue/LYS-424
- Repo: ~/code/betterblend/platform · module: repo root (moves `apps/hub`, edits `apps/launch` + root docs) · tier: A
- Routing: clarity=high blast=high failure-cost=med → T3
- Branch: agent/betterblend-rename-hub-to-library
- Base: `origin/main` @ `c75fa86`

## Task

The codebase says `apps/hub` meaning the **Library** module, while the Outreach
tickets and target-architecture doc say "Hub shell" meaning the **platform**.
That collision will eventually misdirect an agent — AGENTS.md already carries a
standing warning not to use "Hub" in new work.

Rename the directory to `apps/library`, rename the package to
`@betterblend/library`, and sweep the committed docs so "Hub" no longer names
two different things. The terminology glossary already landed in AGENTS.md via
LYS-423; this task makes the code match it.

**This is a rename, not a refactor.** No behaviour changes. No file contents
change except identifiers, paths, and prose.

## Definition of done

- [ ] **`git mv apps/hub apps/library`** — use `git mv` so history is preserved.
      139 files. Do not copy-and-delete.
- [ ] `apps/library/package.json` name → `@betterblend/library`. Nothing outside
      the package references the old name except `apps/library/CLAUDE.md`, so this
      is a two-file change; verify with a grep afterwards rather than assuming.
- [ ] `pnpm-workspace.yaml` needs **no change** — it globs `apps/*`. Confirm, do
      not edit.
- [ ] `pnpm install` run so `pnpm-lock.yaml` picks up the importer-path and
      package-name change. The lockfile diff should be confined to that; no
      dependency version may move.
- [ ] `apps/library/CLAUDE.md` — self-references to `apps/hub/` and
      `@betterblend/hub` updated. **Read the whole file before editing** (AGENTS.md
      "What NOT to Do"): it carries the Library module's own RLS/RBAC/storage
      conventions, none of which change here.
- [ ] `AGENTS.md` — five path references (lines ~49, ~121, ~146, ~227 and the
      Terminology entry ~130). The Terminology entry currently reads "`apps/hub`
      is legacy naming until the LYS-424 rename lands" — that rename is now this
      commit, so it must read as done, not pending.
- [ ] **`apps/launch` references updated — 11 of them.** These point at
      `apps/hub/src/lib/spine.ts` and `apps/hub/supabase/platform-migrations/*`:
      - `apps/launch/README.md`
      - `apps/launch/src/lib/supabase/server.ts` (comment)
      - `apps/launch/supabase/dry-run/00_public_spine_stub.sql` (comments)
      - `apps/launch/supabase/local/00_public_spine_stub_local.sql` (comments)
      - `apps/launch/supabase/platform-migrations/APPLY-ORDER.md`
      - `apps/launch/supabase/platform-migrations/002_launch_policies.sql` — see
        constraint below, this one is special
- [ ] **Doc sweep** in `AUDIT.md` (7 "Hub") and
      `outreach-greenfield-target-architecture.md` (6 "Hub"):
      - `Hub shell` → `platform shell` — 5 occurrences, all meaning the platform
      - remaining `Hub` → `Library` **only where the document module is meant**.
        Read each in context; some may already correctly mean the platform.
- [ ] `grep -rn '\bapps/hub\b\|@betterblend/hub' . --exclude-dir=node_modules --exclude-dir=.git`
      returns nothing. `grep -rniw 'hub' ` returns only intentional survivors:
      `NEXT_PUBLIC_HUB_URL` (assumption 1) and historical migration filenames.
- [ ] `./gates.sh` passes at the repo root.
- [ ] **A real production build succeeds:** `pnpm --filter @betterblend/library build`
      — note the new package name. Gates never build, and this rename is exactly
      the kind of change that typechecks clean while breaking a path.
- [ ] `.agent/SUMMARY.md` written: what changed, gate + build results, assumptions
      beyond this spec, and a drafted share-with-client message.
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.
- [ ] Final step, after everything above: **commit your work to the branch**, then
      run `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/rename-hub-to-library finished`
      (or `gates-failed` if gates are still red after your one retry). A branch
      with uncommitted work is not done — there would be nothing to push. "Stop
      at the branch" is satisfied by committing and stopping, not by leaving the
      work in the working tree.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the
  conservative judgment call and record it in `.agent/SUMMARY.md`.
- **Do NOT rename `NEXT_PUBLIC_HUB_URL`.** See assumption 1. Leaving it is
  deliberate, not an oversight — say so in the summary so the next reader does
  not "fix" it.
- **Do NOT change the Vercel project's Root Directory.** It is a dashboard
  setting, not a repo file, and it is the orchestrator's checkpoint. See
  assumption 2.
- `apps/launch/supabase/platform-migrations/002_launch_policies.sql` is
  **checkpoint-applied to production by hand.** Its `apps/hub/...` references are
  in comments and in one `hint =` string inside an exception. Update the paths —
  they are wrong otherwise — but change **nothing else** in that file, and call
  it out prominently in the summary so Zach knows a production-applied file moved.
- Do NOT touch any `.sql` DDL beyond those path strings. No policy, no table, no
  function changes anywhere.
- Do NOT reformat, reorder, or "improve" any file you are already touching. A
  rename diff must be readable as a rename.
- Do NOT add or change a single dependency version.
- Do NOT add a test runner or test files — that gap is deliberate.
- If gates or the build fail: fix using the failure output, retry ONCE. If still
  failing, stop and write what you tried and the remaining failure to
  `.agent/SUMMARY.md`.

## Canonical examples

- `apps/launch/` and `apps/shell/` — the directory-name / package-name convention
  to match (`apps/launch` ↔ `@betterblend/launch`). `apps/library` ↔
  `@betterblend/library` follows the same shape.
- `AGENTS.md` → Terminology section — the established voice for stating what a
  name means and what it no longer means. The `franchise-hub` entry, rewritten in
  LYS-430, is a good model for retiring a name cleanly.

## Assumptions (made by the spec-writer — review these first)

1. **`NEXT_PUBLIC_HUB_URL` is deliberately NOT renamed.** It is set in Vercel and
   read by `apps/shell/app/page.tsx:18` to build the Library launcher tile.
   Renaming it in code without simultaneously updating the Vercel environment
   variable on the shell project makes the tile's URL `undefined` and breaks the
   launcher. → Deferred to a separate coordinated change; the repo keeps the old
   name for now. `turbo.json` and `.env.example` keep it too, for consistency.
2. **The Vercel Root Directory change is an orchestrator checkpoint, not part of
   this branch.** Project `betterblend-library`
   (`prj_nIBOtmcbIMRcyGFNoSpqL6HQi4gI`) has `Root Directory = apps/hub`. Once this
   merges that path no longer exists, so the production build fails until the
   setting is changed to `apps/library`. **Vercel keeps serving the last
   successful production deployment when a build fails, so there is no outage** —
   but there is a red build in the window. Sequencing is the orchestrator's to
   run; the worker must not attempt it and has no credentials to.
3. **`apps/hub/supabase/` moves with the directory.** It holds the LYS-421
   platform spine migrations, which `apps/launch`'s SQL comments point at. Those
   pointers are updated; the SQL files themselves move untouched.
4. **"Hub" in the two docs is read in context, not blind-replaced.** The whole
   point of this ticket is that "Hub" names two different things. A global
   find-and-replace would corrupt the platform-shell meaning it is meant to fix.
5. **The lockfile will change** even though no dependency does — the importer key
   and package name move. That is expected; a dependency *version* moving is not.
