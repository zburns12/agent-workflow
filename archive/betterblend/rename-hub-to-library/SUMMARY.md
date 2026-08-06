# LYS-424 — Rename `apps/hub` → `apps/library`

Branch: `agent/betterblend-rename-hub-to-library` · Base: `origin/main` @ `c75fa86`

## What changed

Pure rename + terminology sweep. **No behaviour changes.** No `.sql` DDL, no
policy/table/function changes, no dependency added, removed, or version-bumped.

| Area | Change |
|------|--------|
| Directory | `git mv apps/hub apps/library` — **139 files**, all recorded by git as renames (`R`), history preserved |
| Package | `apps/library/package.json` name → `@betterblend/library` |
| `pnpm-workspace.yaml` | **No change needed** — confirmed it globs `apps/*` |
| `pnpm-lock.yaml` | Importer key `apps/hub:` → `apps/library:`, block re-sorted after `apps/launch:` |
| `apps/library/CLAUDE.md` | Self-references updated; the "left alone until LYS-424" framing now reads as done |
| `AGENTS.md` | 5 path refs + the Terminology entry, which now states the rename has landed |
| `apps/launch` (6 files) | All **11** `apps/hub/...` pointers updated |
| `AUDIT.md` | 10 "Hub" → platform wording |
| `outreach-greenfield-target-architecture.md` | 9 "Hub" → platform wording |
| `.npmrc` | Stale comment naming the module `hub` — see judgment call 3 |

## Results

- `./gates.sh` — **PASS** (lint: pass, typecheck: pass; no test runner configured). First run, no retry needed.
- `pnpm --filter @betterblend/library build` — **PASS**. Real production build, 17/17 static pages generated, middleware emitted.
- `pnpm install --frozen-lockfile` — **PASS**, proving the lockfile is consistent with the renamed workspace.
- Gate grep `\bapps/hub\b|@betterblend/hub` — **returns nothing**.

## ⚠️ Production-applied file was modified

**`apps/launch/supabase/platform-migrations/002_launch_policies.sql` is
checkpoint-applied to production by hand, and this commit touches it.**

Three lines changed, all path strings, all `apps/hub/` → `apps/library/`:

- line 15 — comment
- line 33 — comment
- line 52 — the `hint =` string inside the `raise exception`

No DDL, no policy, no predicate, nothing else in the file changed. Re-applying it
is not required — the change is cosmetic to the applied object. Verified by
reading the full diff of that file in isolation.

## Deliberate non-changes (do not "fix" these)

1. **`NEXT_PUBLIC_HUB_URL` is NOT renamed.** It is set in Vercel and read by
   `apps/shell/app/page.tsx:18` to build the Library launcher tile. Renaming it in
   the repo without simultaneously updating the Vercel env var on the shell project
   makes the tile URL `undefined` and breaks the launcher. Deferred to a separate
   coordinated change. `turbo.json` and `.env.example` keep the old name too, for
   consistency. **This is deliberate, not an oversight.**
2. **The `hub` tool slug** in `packages/auth/src/roles.ts` and `apps/shell/app/page.tsx`
   is untouched — it is the value stored in `public.user_roles.tool`, so renaming it
   is a data migration, not a rename.
3. **Vercel Root Directory not changed** — dashboard setting, not a repo file, and
   no credentials here. Project `betterblend-library`
   (`prj_nIBOtmcbIMRcyGFNoSpqL6HQi4gI`) still has `Root Directory = apps/hub`.
   **Once this merges, production builds fail until it is set to `apps/library`.**
   Vercel keeps serving the last successful production deployment, so there is no
   outage — but there is a red build in that window. Orchestrator checkpoint.
4. **Historical proper nouns kept:** `franchise-hub` (the deleted Supabase project),
   "Franchise Hub" (the Linear project's literal current name), the `Franchise Hub`
   titles in `apps/library/docs/` and `apps/library/prompts/` planning docs, and
   `hub.lysten.dev` in `.env.example` (a real deployed hostname).
   `apps/launch/supabase/*seeds*` say "location HUB" in client-authored checklist
   prose about a third-party system — unrelated, left alone.

## Judgment calls made without asking (per spec constraint)

1. **AGENTS.md historical mentions were reworded, not kept verbatim.** The spec's
   done-check requires `grep '\bapps/hub\b'` to return *nothing*, which conflicts
   with prose like "renamed from `apps/hub`". Resolved in favour of the grep gate:
   those two spots now read "the legacy `hub/` directory" and "the legacy `hub`
   directory and package naming" — same meaning, no matching token.

2. **All 19 "Hub" occurrences in the two docs meant the platform, none meant the
   document module.** Each was read in context as the spec required. `AUDIT.md`
   (10) and `outreach-greenfield-target-architecture.md` (9) are both about
   reparenting the outreach SaaS onto the platform shell — auth, chrome, claims,
   role model. So the sweep was `Hub shell` → `platform shell` (5, as the spec
   predicted) and the remaining 14 → `platform` / `the platform`, with zero
   `Hub` → `Library` substitutions. `outreach-greenfield...md:99` already said
   "alongside Connect/Library/Launch" correctly. Actual counts were 10 and 9, not
   the spec's estimate of 7 and 6.

3. **`.npmrc:4` — changed `hub` to `outreach`, not to `library`.** The comment read
   "The workspace runs two React majors (shell/launch on 19, hub on 14/18)". The
   token `hub` there names the Library module, so it is in scope for this sweep —
   but LYS-448 moved Library to Next 15.5 / React 19, so "library on 14/18" would
   have been a knowingly false statement. Verified from the four `package.json`
   files that **outreach** (`next ^14.2.35`, `react ^18.2.0`) is now the sole
   React-18 holdout, so `outreach` is the accurate name. One token changed; the
   hoist-pattern rules below it are untouched. Flagging because this is the only
   edit in the commit that corrects a fact rather than purely renaming.

4. **The lockfile was hand-edited rather than left as `pnpm install` produced it.**
   A plain `pnpm install` re-resolved unrelated transitive deps: `postcss`
   8.4.31 → 8.5.21 under `apps/library`, `jiti` 2.7.0 → 1.21.7 in the outreach vite
   peer chain, plus `eslint-import-resolver-typescript` peer-key restructuring —
   123 deletions. That violates "no dependency version may move". So the lockfile
   was reverted and the importer block was moved and re-keyed by hand, then
   validated with `pnpm install --frozen-lockfile` (passed). The diff is now 41
   added / 41 removed; every removed line has an identical added counterpart except
   the key itself. **That pre-existing resolution drift still exists** and will
   surface on whoever next runs a plain `pnpm install` — worth a separate ticket.

## Share-with-client message (draft)

> Renamed the Library module's folder and package from `hub` to `library` so the
> codebase matches what we actually call the product. Purely a naming cleanup —
> no functional changes, and the app builds and passes all checks. This clears up
> an ambiguity where "Hub" was being used for two different things (the document
> library and the overall platform), which was a recurring source of confusion.
> One follow-up on our side: a deployment setting needs to point at the new folder
> name when this ships. No user-facing impact.

## Status

Committed to the branch. **Not merged, not pushed to main, not deployed.**
