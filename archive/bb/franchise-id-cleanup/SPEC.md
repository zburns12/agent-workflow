# Spec: Better Blend / franchise-id-cleanup

- Linear issue: https://linear.app/lysten/issue/LYS-490/consolidate-location-identifiers-and-rename-the-store-phone-label
- Repo: ~/code/betterblend/platform · module: apps/launch · tier: A
- Routing: clarity=high blast=low (label/UI consolidation in one app, no schema change) failure-cost=low → T2
- Branch: agent/bb-franchise-id-cleanup
- Worktree root: /Users/zachburns/code/.worktrees/bb/franchise-id-cleanup (your cwd is apps/launch inside it)

## Task

In the Launch module, consolidate the location identifier fields so the UI shows ONE authoritative **Franchise ID**, and rename the location phone label to **Store Phone**. Today the form has both a required "Center Name" field (column `center_name`) and a separate "Franchise ID" field (column `franchise_id`, placeholder "Defaults to Center Name", and the mapper already writes `franchise_id = fid || center` in `apps/launch/src/lib/launch.ts:99`). The client annotated: rename Center Name → Franchise ID, remove the duplicate Franchise ID field, preserve data, rename Phone → Store Phone everywhere, and update validation/help copy.

This is a UI/copy consolidation only — DO NOT rename or drop any database column (a `center_name` rename would break the spine-backfill migration 003 and seeds, and the repo's own rule requires expand/contract for renames; out of scope).

## Definition of done

- [ ] `LocationForm.tsx` (apps/launch/src/app/(app)/launch/components/LocationForm.tsx): the "Center Name" field (~line 247) is relabeled **Franchise ID** (still required); the separate "Franchise ID" input (~line 255, placeholder "Defaults to Center Name") is removed. The mapper keeps writing `franchise_id` = the same value as `center_name` on save (drop the `fid` input key; in `inputToColumns` set `franchise_id` from the center value) so the two columns stay consistent going forward.
- [ ] The "Phone" field label (~line 297) becomes **Store Phone**; the detail row label at StoreDetailClient.tsx:219 likewise.
- [ ] Store Summary (`LaunchClient.tsx`): the two columns "Franchise ID (fid)" and "Center Name (center)" collapse to ONE column labeled **Franchise ID**, sourced from `center` (the authoritative value). Remove the `fid` sort key/column and its `<td>` — remember the header `COLUMNS` array and the positional `<td>` list in `Row()` (~lines 364-392) must be edited together, and `SortKey`/`compare()` updated. Remove `fid` from the search haystack (~line 118).
- [ ] Detail page (`StoreDetailClient.tsx`): the "Center Name" row (~line 205) is relabeled **Franchise ID**; the now-duplicate "Franchise ID" row (~line 206) and the franchise-id chip next to the stage badge (~lines 173-175) are removed so the id appears once.
- [ ] Validation/help copy no longer says "Center Name": the client-side footer copy (LocationForm.tsx ~lines 325-328), and the server message "Center Name is required." in `apps/launch/src/app/(app)/launch/actions.ts:31` — all say Franchise ID.
- [ ] No database migration, no column rename, no data rewrite. Existing rows (including the 3 seed rows where `franchise_id` ≠ `center_name`) keep their stored values.
- [ ] `./gates.sh` passes — run it from the WORKTREE REPO ROOT (`/Users/zachburns/code/.worktrees/bb/franchise-id-cleanup`), not from apps/launch.
- [ ] `/Users/zachburns/code/.worktrees/bb/franchise-id-cleanup/.agent/SUMMARY.md` written: what changed, gate results, assumptions beyond this spec, and a drafted share-with-client message. That path is the WORKTREE ROOT, spelled absolutely on purpose — your cwd is apps/launch, and a relative `.agent/` lands there where the orchestrator's completion watch never sees it (LYS-493).
- [ ] STOP at the branch. Do not merge, do not push, do not deploy, do not apply anything to any hosted Supabase project.
- [ ] Final step, after everything above: **commit your work to the branch**, then run `~/code/agent-workflow/phase2-kit/bin/announce-done.sh bb/franchise-id-cleanup finished` (or `gates-failed` if gates are still red after your one retry). A branch with uncommitted work is not done (LYS-482). Before announcing, confirm both halves yourself: `git log --oneline` shows your commit(s), and the SUMMARY.md path above exists exactly as written.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the conservative judgment call and record it in .agent/SUMMARY.md.
- Follow the repo AGENTS.md. Minimal diff: expected surface is `LocationForm.tsx`, `LaunchClient.tsx`, `StoreDetailClient.tsx`, `launch/actions.ts`, `lib/launch.ts`. Touch nothing outside apps/launch.
- Package manager is pnpm (never npm/yarn). No new dependencies. No test runner — this repo deliberately has none; gates are lint + typecheck.
- A parallel task (bb/start-date) is touching the same form/detail/summary files on another branch; keep your diff minimal so merge conflicts stay trivial. Do not attempt to coordinate with it.
- Do NOT commit `.agent/**` or `.claude/settings.local.json` (they are excluded on purpose).
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop and write what you tried and the remaining failure to .agent/SUMMARY.md.

## Canonical examples

- `apps/launch/src/lib/launch.ts:76-123` — `rowToLocation` / `inputToColumns` / `blankInput`: the three mapping points that must stay consistent when the `fid` input key is removed.
- `apps/launch/src/app/(app)/launch/LaunchClient.tsx:29-73` and `:364-392` — SortKey union, COLUMNS const, and the positional `<td>` list that must be edited together.

## Assumptions (made by the spec-writer — review these first)

1. "One authoritative Franchise ID" → the `center_name` column relabeled, with the `franchise_id` input removed → matches the client's annotation direction (rename Center Name → Franchise ID, remove the second field); `center_name` is the NOT NULL, always-populated column.
2. DB columns untouched → renaming `center_name` would break migration 003's name-matching backfill and the repo's migrate-first rule requires expand/contract for renames; a pure UI consolidation delivers the client-visible outcome reversibly.
3. The 3 rows where the hidden `franchise_id` differs from `center_name` (Lexington #1, Xavier, Downtown Cincinnati) keep their stored `franchise_id` but it is no longer displayed; saving those locations from the form will overwrite `franchise_id` to match — flagged for Zach rather than blocked on.
4. "anywhere location phone data is entered or displayed" → the form field and the detail row (the only two phone surfaces found; Store Summary has no phone column) — no phone column added anywhere.
