# Spec: Better Blend / location-people

- Linear issue: https://linear.app/lysten/issue/LYS-489/assign-people-to-locations-and-expose-contact-profiles-from-location
- Repo: ~/code/betterblend/platform · module: apps/launch · tier: A
- Routing: clarity=med (surfaces well-mapped; role model pinned below) blast=med-high (new join table + RLS + three UI surfaces) failure-cost=med-high → T3 + Codex review
- Branch: agent/bb-location-people
- Worktree root: /Users/zachburns/code/.worktrees/bb/location-people (your cwd is apps/launch inside it)
- Base: origin/main @ 2f1b3dc (includes LYS-488's launch.people + /profiles and LYS-490's relabels)

## Task

Let an admin assign existing people (from `launch.people`, LYS-488) to a location with a location-specific role — Owner/Operator, Co-owner, or General Manager — and expose those people's contact details through the location workflow: the location detail page renders Owner/Operator and Co-owners from assignments and gains a **General Managers** section (with email/cell blurb) below Co-owners, and the Store Summary owner column exposes assigned profile details on click. Profiles remain reachable for quick outreach without editing the location.

## Definition of done

- [ ] New migration `apps/launch/supabase/platform-migrations/006_launch_location_people.sql` (006 — 005 is merged, 004 lives on the unmerged LYS-491 branch; do not reuse either): `launch.location_people` with `id uuid pk default gen_random_uuid()`, `location_id uuid not null references launch.launch_locations(id) on delete cascade`, `person_id uuid not null references launch.people(id) on delete cascade`, `role text not null check (role in ('owner_operator','co_owner','general_manager'))`, `assigned_at timestamptz not null default now()`, `unique (location_id, person_id)`, index on `location_id` — modeled exactly on `location_checklists` (001_launch_schema.sql:176-186, including its location_id naming-hazard comment). Full 005-style hygiene: search_path, both guard DO blocks, COMMENT ON, explicit `GRANT SELECT, INSERT, UPDATE, DELETE ... TO authenticated, service_role`, RLS enabled, policy pair named "Provisioned users read people assignments" / "Admins manage people assignments" (002:94-103 naming).
- [ ] `APPLY-ORDER.md` gains the new row (🚧 AUTHORED, NOT YET APPLIED) and the three hard-coded local apply lists get the 006 line — `supabase/local/apply_platform_local.sh` (~line 90) and BOTH lists in `supabase/dry-run/dry_run.sh` (~lines 69 and 144). APPLY-ORDER.md alone is not consumed mechanically (this exact miss was LYS-491's audit finding). Nothing applied to any hosted project.
- [ ] New `apps/launch/src/lib/assignments.ts` (or extend `lib/people.ts`): `ASSIGNMENT_ROLES` const + `AssignmentRole` type + labels ("Owner / Operator", "Co-owner", "General Manager"), `LocationPersonRow`/`LocationPerson` types + mapper, following `lib/checklists.ts`'s AssignmentSummary shape conventions.
- [ ] Assignment server actions (new `assignments/actions.ts` colocated where the panel lives, or in `launch/[id]/`): `assignPerson(locationId, personId, role)` via `.upsert(..., { onConflict: "location_id,person_id" })`, `unassignPerson(assignmentId)`, `updateAssignmentRole(assignmentId, role)` — each guarded by a `denyIfNotAdmin()` copied from `profiles/actions.ts:45` (the service-role client bypasses RLS; the app enforces the admin contract — this is the landed LYS-488 pattern, and checklists' missing gate is out of scope, tracked as LYS-501). Revalidate `/launch/[id]`, `/launch`, and `/profiles/[id]` as applicable; return the `{ ok } | { ok:false, error }` union.
- [ ] Location detail (`launch/[id]/`): a **People** panel mirroring `LocationChecklists.tsx` (person `<select>` grouped/labeled by category + a role `<select>` + Assign button, assigned list with role label, mailto/tel links via `mailtoHref`/`telHref` from lib/people.ts, a link to `/profiles/[id]`, and × unassign). Data loaded in `launch/[id]/page.tsx` alongside `loadChecklists` (assignments for this location with a same-schema embed to `people`, plus all people for the picker — launch→launch embeds are fine; only cross-schema embeds are forbidden).
- [ ] Detail grid rendering: when assignments exist, the "Owner / Operator" row shows the assigned owner_operator's name (linked to their profile) and the "Co-owners" row shows the count of co_owner assignments; a **General Managers** section appears below Co-owners listing each GM with a short blurb (name · email mailto · cell tel). When a location has NO assignments, the legacy denormalized `owner_name`/`co_owners` values render exactly as today (fallback, no regression).
- [ ] Store Summary (`LaunchClient.tsx`): the owner cell (Row, ~lines 363-382) becomes a click target (with `e.stopPropagation()` — the row itself navigates) that opens an anchored card following `RowMenu.tsx`'s absolute-position pattern, listing the location's assigned people (role, name, email, phone, profile link); primary name = assigned owner_operator (fallback `loc.owner`), pill = co_owner count (fallback `loc.coOwners`). Locations with no assignments keep today's exact render and the click shows the legacy values with a "no profiles assigned yet" note. Summary data comes from one additional select in `launch/page.tsx` (all `location_people` with the people embed), joined in JS.
- [ ] Location edit form untouched — `owner`/`coOwners` legacy fields keep working; assignments are managed only through the new panel.
- [ ] `./gates.sh` passes — run from the WORKTREE REPO ROOT (`/Users/zachburns/code/.worktrees/bb/location-people`), not apps/launch.
- [ ] `/Users/zachburns/code/.worktrees/bb/location-people/.agent/SUMMARY.md` written: what changed, gate results, data-model decisions beyond this spec, drafted share-with-client message. WORKTREE ROOT path, absolute on purpose (LYS-493).
- [ ] STOP at the branch. No merge, no push, no deploy, no hosted DDL (`supabase db push`/`link` never).
- [ ] Final step, after everything above: **commit to the branch**, then run `~/code/agent-workflow/phase2-kit/bin/announce-done.sh bb/location-people finished` (or `gates-failed` after your one retry). Confirm first: `git log --oneline` shows your commit(s) and the SUMMARY.md path exists exactly as written (LYS-482).

## Constraints

- Single pass, no clarifying questions — conservative calls recorded in SUMMARY.md.
- Follow AGENTS.md + apps/launch/README.md. Touch nothing outside apps/launch. pnpm only. No new dependencies, no test runner, no popover library — build the click-card from the RowMenu pattern.
- `launch` schema only; never reference `public.profiles` (login identity ≠ franchise people); no cross-schema supabase-js embeds; data access via the module's existing service client; never import it into a client component.
- Do NOT backfill `owner_name`/`co_owners` into people/assignments, and do NOT remove those columns — fallback rendering covers the transition; backfill is a human/data decision for later.
- The unmerged LYS-491 branch (PR #18) touches LaunchClient/StoreDetailClient/lib/launch.ts — keep your diff minimal; conflicts resolve at merge order.
- If gates fail: fix from output, retry ONCE, then stop and write the remaining failure to SUMMARY.md.

## Canonical examples

- `001_launch_schema.sql:176-193` + `002_launch_policies.sql:94-103` — the join-table + policy-pair template.
- `apps/launch/supabase/platform-migrations/005_launch_people.sql` — freshest full migration hygiene (guards, grants, comments, trigger).
- `apps/launch/src/app/(app)/launch/[id]/LocationChecklists.tsx` + `checklists/actions.ts:194-225` + `launch/[id]/page.tsx:55-134` — the location-side assignment panel, upsert/delete actions, and data-load pattern to mirror.
- `apps/launch/src/app/(app)/profiles/actions.ts:45` — `denyIfNotAdmin()` to copy verbatim.
- `apps/launch/src/app/(app)/launch/components/RowMenu.tsx:34-44` — anchored absolute-position card + stopPropagation pattern for the owner-cell click card.
- `apps/launch/src/lib/people.ts:146-171` — `looksLikeEmail`/`mailtoHref`/`telHref` for the GM contact blurbs.

## Assumptions (made by the spec-writer — review these first)

1. Role vocabulary is a hard CHECK (`owner_operator`, `co_owner`, `general_manager`) unlike people.relationship's free text → the issue names exactly these three and downstream rendering branches on them; widening later is an additive CHECK swap (the company_contact_selection migration shows the pattern).
2. One role per person per location (`unique (location_id, person_id)`) → a person being simultaneously Owner and GM at the same store has no rendering answer; if it ever happens, unassign/reassign.
3. Legacy `owner_name`/`co_owners` stay and render as fallback when no assignments exist → avoids a day-one regression on all 25 locations and defers backfill (a data decision, not a code one).
4. "Hover or click" → click → no popover/hover-card component exists in the app, the row itself is a click-navigation target (hover cards fight it), and click works on touch. RowMenu is the in-house pattern.
5. Store Summary counts come from co_owner assignments when any assignment exists for that location, else the legacy int → mixed sources per row would double-count.
6. Profile detail page NOT extended with an assigned-locations list → criterion 5 ("profile exposes enough contact info for quick outreach") is already satisfied by the landed profile page; adding location lists there is scope the capture didn't ask for.