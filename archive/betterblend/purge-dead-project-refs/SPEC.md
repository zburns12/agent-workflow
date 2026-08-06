# Spec: betterblend / purge-dead-project-refs

- Linear issues: https://linear.app/lysten/issue/LYS-451 (unit 4) and
  https://linear.app/lysten/issue/LYS-430 (undocumented doc impact)
- Repo: ~/code/betterblend/platform · module: repo root (touches apps/launch, apps/hub, data-move) · tier: A
- Routing: clarity=high blast=high failure-cost=med → T3
- Branch: agent/betterblend-purge-dead-project-refs
- Base: stacked on `chore/bb-agent-repo-hygiene` (PR #4), not plain `origin/main` — see assumption 1.

## Task

Two Supabase projects were **permanently deleted on 2026-08-05**:
`franchise-hub` (`muszfnqanwigcmkcefyw`) and `betterblend-launch`
(`bsjzozjzmxaldeiayvvj`). They were the rollback floors for the LYS-421 and
LYS-422 cutovers; both cutovers are long since stable on
`betterblend-platform` (`herahfrfgdstijhduaqf`), and rollback to either old
project is now impossible. The repo still describes both as live, idle,
retained assets, and still carries tooling that points at them.

Bring the repo in line with that reality: correct every reference so it
reads as "deleted", delete the legacy migration set that only ever built the
old standalone `public`-schema shape, and rewire the local-dev database
scripts that depended on it. This is documentation and dev-tooling only —
**no application code, no hosted database, and no schema on
`betterblend-platform` is touched by this task.**

## Definition of done

- [ ] `apps/launch/supabase/migrations/` is deleted in full (6 files,
      `20260602000001_create_launch_locations.sql` through
      `20260716000006_checklist_bullets_and_na.sql`). This is the deleted
      standalone project's history; it creates the five Launch tables in
      `public`, which the app has not read since 2026-07-29.
- [ ] `apps/launch/package.json` — `db:reset` (line 12) no longer leaves a
      local database in a useless state. With `migrations/` gone,
      `supabase db reset` rebuilds to empty, so it must chain into the live
      path: `supabase db reset && pnpm db:platform-local`. Leave `db:start`
      and `db:platform-local` (line 13) working as they do today.
- [ ] `apps/launch/supabase/local/apply_platform_local.sh` — its header
      comments (lines ~15–25) document `../migrations/` as the thing
      `db:reset` applies and call the old project "the rollback floor".
      Both statements are now false. Update the comments to match the new
      `db:reset`; do not change the script's executable logic.
- [ ] `AGENTS.md:111-113` — the `betterblend-launch` "retained idle as the
      LYS-422 rollback floor" passage now states the project was deleted
      2026-08-05 (LYS-451) and that the platform-side rollback
      (`drop schema launch cascade;`) is the only one that remains.
- [ ] `AGENTS.md:132-134` — the `franchise-hub` Terminology entry now states
      deleted 2026-08-05 (LYS-430) rather than "kept idle … until 2026-08-21".
- [ ] `apps/hub/CLAUDE.md:23` — the franchise-hub RETIRED bullet says
      deleted, not retained. Read the file's conventions before editing
      (AGENTS.md "What NOT to Do").
- [ ] `data-move/02_user_mapping.sql:3` — carries a `postgres_fdw` connection
      string to `postgres.muszfnqanwigcmkcefyw`. That server no longer exists,
      so this script cannot run. **Do not delete the file** — annotate it at
      the top as a historical record of the LYS-421 user mapping, explicitly
      unrunnable since 2026-08-05. See assumption 3.
- [ ] `apps/launch/supabase/platform-migrations/APPLY-ORDER.md:6` and its
      lines 17–20/28 describe `betterblend-launch` as intact and as the
      rollback floor. Keep the historical narrative — it explains why the
      files are shaped as they are — but mark the project deleted so no one
      reads it as a live escape hatch. See assumption 4.
- [ ] `grep -rn 'bsjzozjzmxaldeiayvvj\|muszfnqanwigcmkcefyw'` over the repo
      (excluding `node_modules`, `.git`) returns only lines that describe the
      projects as deleted. No reference implies either is reachable.
- [ ] `./gates.sh` passes at the repo root. **Note it is weak cover here:**
      it runs `pnpm lint` + `pnpm typecheck` only — there is no test runner —
      and nothing in this task is TypeScript. Green gates prove you broke
      nothing; they do not prove the task is right. Re-read your own diff
      against the checklist above before declaring done.
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, assumptions
      encountered beyond this spec, and a drafted share-with-client message
      (Tier-A work — keep it short and non-technical; Better Blend's users
      see no change from this task).
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.
- [ ] Final step, after everything above: **commit your work to the branch**, then
      run `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/purge-dead-project-refs finished`
      (or `gates-failed` if gates are still red after your one retry). A branch
      with uncommitted work is not done — there would be nothing to push. "Stop
      at the branch" is satisfied by committing and stopping, not by leaving the
      work in the working tree.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make
  the conservative judgment call and record it in `.agent/SUMMARY.md`.
- Follow AGENTS.md. Minimal diff: touch nothing unrelated to the task.
- **This task explicitly authorizes editing `data-move/` and deleting
  `apps/launch/supabase/migrations/`.** AGENTS.md "What NOT to Do" bars
  touching data-migration code unless the task asks for it — this task asks
  for it, and only for the two files named above. Do not touch any other
  file under `data-move/`, and do not touch `platform-migrations/` or
  `platform-seeds/` SQL beyond the `APPLY-ORDER.md` prose edit.
- Do NOT run any `supabase` command against a hosted project. Nothing in
  this task requires a database connection of any kind.
- Do NOT add a test runner or test files — that gap is deliberate.
- Do NOT add dependencies.
- Do NOT edit `apps/hub/CLAUDE.md` conventions without reading the file
  first; the Library module layers its own RLS/RBAC/storage rules on top of
  the platform RBAC.
- Prose edits: match each file's existing voice and formatting. These are
  documents Zach and future agents read as authority — a correct fact in the
  wrong register is still a regression.
- If gates fail: fix using the failure output, retry ONCE. If still
  failing, stop and write what you tried and the remaining failure to
  `.agent/SUMMARY.md`.

## Canonical examples

- `AGENTS.md` → "Current state vs. target" table and Terminology section —
  the established voice for describing project/module status. Imitate its
  directness ("It is not a live data source — never point code at it").
- `apps/launch/supabase/platform-migrations/APPLY-ORDER.md` lines 11–23 —
  the blockquote pattern used to record an applied/verified state change
  with a date. A good model for annotating a now-dead artifact.
- `apps/launch/supabase/local/apply_platform_local.sh` lines 18–30 — the
  "relationship to the other SQL paths" comment block. This is the block
  that most needs updating; keep its shape.

## Assumptions (made by the spec-writer — review these first)

1. **Base branch.** `dispatch.sh` cuts from `origin/main`, but `origin/main`
   currently has `.agent/` tracked and no `.claude/settings.json`, which
   breaks worker isolation and the permission envelope. This worktree was
   therefore reset onto `chore/bb-agent-repo-hygiene` (PR #4, open, draft).
   → Chose stacking over waiting, because the two changes are independent
   and the hygiene fix is a one-click merge. The resulting PR will show the
   hygiene commit until PR #4 merges; rebase onto `main` after it does.
2. **`db:reset` chaining.** The ticket says only "rewire `db:start`/`db:reset`".
   With `migrations/` deleted, a bare `supabase db reset` yields an empty
   local database and silently breaks local dev — a failure gates cannot see.
   → Chose chaining `db:reset` into the existing `db:platform-local` so one
   command still produces a correct local shape, matching the workflow
   already documented in `apply_platform_local.sh`'s header.
3. **`data-move/02_user_mapping.sql` annotated, not deleted.** LYS-430 never
   mentioned this file. Deleting it would erase the record of how the LYS-421
   identity re-key mapped users — the same re-key that caused the LYS-445
   silent-profile-loss hotfix. → Chose the reversible option: keep the file,
   mark it unrunnable. Deleting it is a separate call for Zach.
4. **`APPLY-ORDER.md` history preserved.** Its references explain why the
   platform files fold the old migrations the way they do. → Chose to mark
   the project deleted rather than strip the narrative, since removing it
   would make the file's rationale unreadable.
5. **`apps/launch/supabase/seeds/new_store_onboarding_checklist.sql` left
   alone.** `platform-seeds/002` was derived from it and is now canonical, so
   the original is arguably dead too — but the ticket does not ask, and it is
   not a reference to a deleted project. → Out of scope; flagged for Zach.
6. **Scope widened to LYS-430.** That ticket was written as pure infra and
   listed no code impact, but deleting franchise-hub stranded three repo
   references. → Folded into this one branch rather than dispatching a second
   near-identical task; both issues are cross-linked in Linear.
