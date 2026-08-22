# LYS-489 — Assign people to locations, expose contact profiles from a location

Branch: `agent/bb-location-people` · base `origin/main` @ `2f1b3dc` · module `apps/launch`

An admin can now assign people from the Personal Profiles directory (`launch.people`,
LYS-488) to a store with a store-specific role — Owner / Operator, Co-owner, or
General Manager — and reach those people's email and cell from the location
workflow without opening an editor.

## What changed

### Database (authored only — nothing applied anywhere)

- **`apps/launch/supabase/platform-migrations/006_launch_location_people.sql`** (new)
  `launch.location_people`: `id`, `location_id` → `launch.launch_locations(id)`
  on delete cascade, `person_id` → `launch.people(id)` on delete cascade,
  `role text not null check (role in ('owner_operator','co_owner','general_manager'))`,
  `assigned_at`, `unique (location_id, person_id)`, index on `location_id`.
  Modeled on `location_checklists` (001:176-186), including its location_id
  naming-hazard comment. Full 005-style hygiene: `SET search_path`, both guard
  DO blocks (tables exist / RLS helpers exist), `COMMENT ON` table + two
  columns, explicit `GRANT SELECT, INSERT, UPDATE, DELETE … TO authenticated,
  service_role`, RLS enabled, policy pair
  "Provisioned users read people assignments" / "Admins manage people assignments".
- **`APPLY-ORDER.md`** — new row 8 (🚧 AUTHORED, NOT YET APPLIED), the 005-not-applied
  callout extended to cover both files with the ordering constraint spelled out
  (005 before 006 — 006 FKs `launch.people`), and a rollback note
  (`drop table launch.location_people;`).
- **`supabase/local/apply_platform_local.sh`** and **both** lists in
  **`supabase/dry-run/dry_run.sh`** — got the 006 apply line **and the missing 005
  line** (see decisions below). Row-count proof blocks in both scripts now count
  `people` and `location_people`.

Nothing was applied to any hosted project. No `supabase link`, no `db push`.

### App

- **`src/lib/assignments.ts`** (new) — `ASSIGNMENT_ROLES`, `AssignmentRole`,
  `ASSIGNMENT_ROLE_LABEL`, `isAssignmentRole`, `LocationPersonRow` /
  `LocationPerson` + mapper, `rowsToLocationPeople`, `byRoleThenName`,
  `groupByLocation`, `withRole`, `ownerOperatorOf`.
- **`src/app/(app)/launch/[id]/actions.ts`** (new) — `assignPerson` (plain
  insert, with unique violations translated), `unassignPerson`,
  `updateAssignmentRole` (same translation). Each opens
  with `denyIfNotAdmin()` copied verbatim from `profiles/actions.ts:45` — the
  service-role client bypasses RLS, so the app enforces the admin contract.
  Revalidates `/launch` at layout scope (covers `/launch` and `/launch/[id]`) plus
  `/profiles/[personId]`. Returns the `{ ok } | { ok:false, error }` union.
- **`src/app/(app)/launch/[id]/LocationPeople.tsx`** (new) — the People panel,
  mirroring `LocationChecklists`: person `<select>` with `<optgroup>`s labeled by
  category, role `<select>`, Assign button; assigned rows carry a profile link,
  mailto/tel contact line, an in-place role `<select>`, and × unassign.
- **`src/app/(app)/launch/[id]/page.tsx`** — `loadPeople()` alongside
  `loadChecklists()`: the store's assignments (same-schema `people(...)` embed)
  and the whole directory for the picker, awaited together.
- **`src/app/(app)/launch/[id]/StoreDetailClient.tsx`** — "Owner / Operator" row
  shows the assigned operator, linked to their profile; "Co-owners" shows the
  assignment count; a full-width **General Managers** block sits directly below
  Co-owners with name · email · cell per GM. `DetailRow` gained an optional
  `href`. Assignment state lives here and is passed down to the panel, so the
  grid and the panel cannot disagree after an assign.
- **`src/app/(app)/launch/page.tsx`** — one additional select for all
  `location_people` (with the people embed), grouped by store id in JS.
- **`src/app/(app)/launch/LaunchClient.tsx`** — the owner cell is a click target
  (`stopPropagation`, since the row navigates) that opens `OwnerCard`, an
  anchored absolute-position card built on the `RowMenu.tsx` pattern: role, name,
  profile link, mailto, tel per assigned person, plus a legacy owner row when no
  operator is assigned. Opening it closes the ⋯ menu and vice versa; the existing
  page-level click handler closes both. Primary name = assigned owner_operator
  (fallback `loc.owner`), pill = co_owner count (fallback `loc.coOwners`).

The location edit form is untouched — `owner` / `coOwners` still save and load
exactly as before; assignments are managed only through the new panel.

## Codex cross-vendor audit — 3 findings, all fixed

A Codex audit returned two majors and one minor, all verified and all real. Each
is fixed below; the migration proof was re-run from scratch afterwards.

### 1. MAJOR — a store could hold two Owner / Operators (data integrity)

`unique (location_id, person_id)` does not imply one owner per store: two
*different* people are two different pairs, so both could be filed as
`owner_operator`. `ownerOperatorOf()` returns the first, so the second would not
surface as a conflict to resolve — it would silently vanish from every screen.

Fixed at all three layers, enforcement first:

- **DB (the enforcement):** migration 006 gained
  `CREATE UNIQUE INDEX IF NOT EXISTS location_people_one_owner_operator_idx ON
  launch.location_people(location_id) WHERE role = 'owner_operator'` — partial,
  because the rule is conditional: `co_owner` and `general_manager` must stay
  free to repeat. Idempotent. The table COMMENT and the header now state both
  uniqueness rules and why the pair key does not cover this one.
- **Action:** `assignPerson` and `updateAssignmentRole` both translate the
  violation through a shared `uniqueViolationMessage()` — "This store already
  has an Owner / Operator. Change or remove the current one first." (`update`
  needed it too: promoting an existing co-owner hits the same index.)
- **Client (convenience only):** the role `<select>` drops the Owner / Operator
  option once the store has one, keeping it on the row that already holds it so
  that select still matches its value. The new-assignment picker falls back to a
  still-offered role if its selection disappears underneath it.

`lib/assignments.ts`'s comment on `ownerOperatorOf` said one owner was true "by
convention rather than by constraint" — that comment was the bug written down,
and now cites the index.

### 2. MAJOR — `assignPerson` could silently overwrite another admin's work

The upsert on `(location_id, person_id)` looked convenient but was only
reachable from a **stale** picker (assigned people are filtered out of it), i.e.
exactly when a second admin had just assigned that person. It would overwrite
their chosen role with no trace.

Now a plain `INSERT`, with the pair-key violation translated to "That person is
already assigned to this store. Change their role on their row instead."
`updateAssignmentRole` is the only path that changes a role, which is what
decision 4 already claimed.

### 3. MINOR — cell and card disagreed about the legacy owner

The summary cell falls back to `loc.owner` *per value*, but `OwnerCard` switched
*wholesale* on `people.length`. A store with legacy owner "Jane" and only a GM
assigned therefore showed Jane in the cell and omitted her from the card — the
one name the user clicked.

`OwnerCard` now mirrors the per-value rule: whenever no `owner_operator`
assignment exists and `loc.owner` is set, a legacy owner row renders above the
assignments — name only, captioned "On the store record — no profile assigned,
so no contact details", with no mailto/tel, since `owner_name` is free text with
no contact data behind it. The no-assignments case keeps its legacy co-owner
count and its "no profiles assigned yet" note.

## Gate results

`./gates.sh` from the worktree repo root — green on the first run before the
audit, and green again after the three fixes, no retry either time:

```
lint: pass
typecheck: pass
outreach-schema: pass
test: pass
```

(The worktree had no `node_modules`; `pnpm install` was run first. No dependency
was added — `pnpm-lock.yaml` is unchanged.)

### Migration verified by execution (re-run after the audit fixes)

`006` has never been syntax-checked before, so it was applied to a **throwaway
`public.ecr.aws/supabase/postgres:17.6.1.141` container** (created and destroyed
inside this task; no hosted project, and not the running `supabase_db_abs`
container, which belongs to a different client). Applied in order: dry-run spine
stub → 001 → 002 → 005 → 006, all clean, and re-applying 006 was a no-op — the
new partial index included (`relation … already exists, skipping`).

Behaviour confirmed against real rows, on a fresh container after the fixes:

- the CHECK rejects `role = 'landlord'`;
- `unique (location_id, person_id)` rejects a second role for the same person at
  the same store;
- **a second, different person as `owner_operator` on the same store is rejected
  by `location_people_one_owner_operator_idx`** — the audit's finding, now
  failing at the database;
- **UPDATE-ing an existing co-owner to `owner_operator` is rejected by the same
  index**, which is why the action translates it too;
- several `co_owner` / `general_manager` rows on one store still insert fine —
  only the owner is capped;
- the same person may be `owner_operator` of a *different* store;
- both violations report SQLSTATE **23505** with the constraint name in the
  message, which is what `uniqueViolationMessage()` matches on;
- deleting a person removes their assignment and leaves the store;
- deleting a store removes its assignments and leaves the person;
- RLS is enabled, both policies exist on `authenticated`, and
  `authenticated` / `service_role` each hold SELECT/INSERT/UPDATE/DELETE.

`dry_run.sh`'s step-9 destructive-statement guard was simulated against the new
file set and still passes.

**Not verified:** the UI at runtime. There is no local Supabase instance up for
this module (`supabase_db_opener` is not running), so the pages were never
rendered against real rows — only linted, typechecked, and built from patterns
already in the app.

## Decisions beyond the spec

1. **The apply lists were missing 005, not just 006.** All three hard-coded lists
   stopped at seed 003, so `launch.people` was never created locally — and 006 FKs
   it, so adding 006 alone would have made every local apply and dry-run fail with
   a missing-relation error. Both lines were added, 005 first. This is the same
   class of miss as LYS-491's audit finding, one file earlier.
2. **Owner NAME falls back per-value; the co-owner COUNT switches wholesale.**
   The spec's rule ("when assignments exist, show the assigned owner_operator")
   leaves open what a store with assignments but no owner_operator shows — a real
   state, since an admin may assign a GM first. Blanking a name the store already
   has would lose information, so the name falls back to `owner_name` whenever
   nobody holds that role. The count does *not* fall back that way: per assumption
   5, once a store has any assignment its co-owner count comes from `co_owner`
   rows only, because mixing sources would double-count the same people. All
   three surfaces — detail grid, summary cell, and (after audit finding 3) the
   owner card — use the identical rule.
3. **`rowToLocationPerson` drops a row it cannot render** rather than defaulting,
   which is the opposite of `rowToPerson`'s "unknown category → professional".
   There is no safe default for a role: an unrecognised value would silently
   render somebody as an owner or a GM. Unreachable today given the CHECK.
4. **Role changes are made in place on the assigned row**, not by re-picking the
   person from the dropdown — an already-assigned person is filtered out of the
   picker, so `updateAssignmentRole` is the only path that changes a role.
   `assignPerson` now *enforces* that with a plain insert (audit finding 2); it
   originally upserted, which quietly contradicted this decision.
5. **Assignment state was lifted into `StoreDetailClient`** instead of living in
   the panel (which is how `LocationChecklists` does it), because the detail grid
   above renders from the same list. Two copies would visibly disagree the moment
   somebody is assigned.
6. **Panel placed above the checklists panel** on the store page — who runs the
   store reads before the opening tasks.
7. **`revalidatePath("/profiles/[id]")` is called even though the profile page
   shows no assignments today** (assumption 6 — that page was left alone). It is
   one line and it is the page that goes stale first if a "stores" list is ever
   added there.

## Known gaps / follow-ons (not fixed here)

- **Store Summary search and sort still read `loc.owner`**, the legacy column. A
  store whose displayed owner comes from an assignment will not match that
  person's name in the search box, and the Owner(s) column sorts by the legacy
  value. Out of the spec's scope and it would widen the diff into LYS-491's
  files; worth its own ticket.
- **No backfill of `owner_name` / `co_owners` into people/assignments**, per the
  spec. Both columns remain, written by the edit form and read as fallback. Until
  a human decides who "Smith & Jones" is, every existing store renders exactly as
  it did before this change.
- **Checklist assignment actions still have no admin gate** — LYS-501, untouched.
- 005 and 006 both still need an orchestrator apply checkpoint, **005 first**,
  before the People panel is deployed.

## Draft message to share with the client

> You can now put names to your stores. On any location's page there's a new
> **People** section: pick someone from your Personal Profiles directory, choose
> whether they're the Owner/Operator, a Co-owner, or the General Manager, and
> they're attached to that store. Their email and cell show up right there as
> tap-to-call/tap-to-email links, and General Managers get their own section on
> the store's detail page so you're not hunting for who runs the place.
>
> On the Store Summary, clicking the owner name in any row pops up a small card
> with everyone assigned to that store — role, name, email, phone — so you can
> reach any of them without leaving the list.
>
> Stores you haven't assigned anyone to yet look exactly as they do today, using
> the owner name and co-owner count already on the record. Nothing was changed or
> moved; the new assignments sit alongside what's there, and you can fill them in
> store by store whenever it suits you.
>
> One note: this needs a short database update applied before it goes live —
> we'll schedule that with you.
