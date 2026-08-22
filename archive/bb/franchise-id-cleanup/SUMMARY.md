# LYS-490 — Consolidate location identifiers, rename Store Phone

## What changed

UI/copy consolidation only, scoped to `apps/launch`. No DB migration, no column
rename, no data rewrite.

- **`src/lib/launch.ts`**
  - Removed `fid` from `LocationInput` and `blankInput`.
  - `inputToColumns` now writes `franchise_id: center` directly (previously
    `input.fid.trim() || center`), so every save keeps `franchise_id` in sync
    with `center_name` going forward.
  - `Location.fid` (the read-side UI type) and `rowToLocation`'s
    `fid: r.franchise_id ?? ""` mapping were left in place — they still read
    the DB column faithfully, they're just no longer rendered anywhere in the
    UI. `LocationRow.franchise_id` (DB row shape) is untouched.

- **`src/app/(app)/launch/components/LocationForm.tsx`**
  - "Center Name" field relabeled to **Franchise ID** (still required, still
    bound to `f.center`).
  - The separate "Franchise ID" input (`f.fid`, placeholder "Defaults to
    Center Name") removed entirely.
  - "Phone" field relabeled to **Store Phone**.
  - Footer validation copy ("Center Name and City ... required.") now reads
    "Franchise ID and City ... required."

- **`src/app/(app)/launch/actions.ts`**
  - Server-side validation message: `"Center Name is required."` →
    `"Franchise ID is required."`

- **`src/app/(app)/launch/LaunchClient.tsx`** (Store Summary)
  - `SortKey` union: removed `"fid"`.
  - `COLUMNS`: removed the separate `{ key: "fid", label: "Franchise ID" }`
    entry; the remaining `center` column is now labeled **Franchise ID**
    (still sorts/reads off `Location.center`, i.e. `center_name`).
  - Search haystack: removed `l.fid`.
  - `Row()`: removed the `loc.fid` `<td>`; the `loc.center` `<td>` now carries
    the bold/primary-colored "identifier" styling the old `fid` cell had.

- **`src/app/(app)/launch/[id]/StoreDetailClient.tsx`** (detail page)
  - Removed `fid: loc.fid` from the `LocationForm` `initial` object (the
    input type no longer has that key).
  - Removed the franchise-id chip next to the stage badge.
  - "Center Name" detail row relabeled to **Franchise ID** (value now
    `loc.center`); the separate "Franchise ID" row (`loc.fid`) removed.
  - "Phone" detail row relabeled to **Store Phone**.

## Gates

Ran `./gates.sh` from the worktree root
(`/Users/zachburns/code/.worktrees/bb/franchise-id-cleanup`). `node_modules`
was missing on first run (fresh worktree), so I ran `pnpm install` once, then
re-ran gates:

```
lint: pass
typecheck: pass
outreach-schema: pass
test: pass
```

All green on the first real attempt after installing deps — no retry needed.

## Assumptions beyond the spec

1. **Grid layout gap in `LocationForm`.** The form is a 2-column grid where
   "Center Name"/"Franchise ID" used to pair up. Removing the second field
   leaves the Franchise ID field alone in its row, with an empty cell beside
   it (next to it in the grid is now blank space before "Owner / Operator" /
   "Entity Name" on the next row). I did not re-pair fields to fill the gap —
   the spec only asked for field removal, not a layout redesign, and
   reshuffling field order/pairing felt like scope creep + more collision
   risk with the parallel `bb/start-date` branch touching the same file.
   Purely cosmetic (one empty grid cell); flagging in case the client wants
   it tightened later.

2. **Kept `Location.fid` / `rowToLocation`'s mapping of it, even though
   nothing renders it anymore.** The spec's DoD only asked to drop `fid` from
   the *input* side (the form/mutation path) and to stop *displaying* it
   read-side. It didn't ask to strip `franchise_id` out of the read-side type
   or the `SELECT_COLUMNS` query. Since `LocationRow`/`SELECT_COLUMNS` still
   fetch `franchise_id` from the DB (correctly — the 3 seed rows where it
   diverges from `center_name` still have real stored values), I left
   `Location.fid` as a harmless unused-in-UI field rather than deleting it,
   to minimize blast radius and avoid touching the DB-facing column list.

3. **The 3 divergent rows (Lexington #1, Xavier, Downtown Cincinnati).** As
   the spec called out, their stored `franchise_id` is no longer displayed
   anywhere, and any edit+save from the (now single-identifier) form will
   overwrite `franchise_id` to equal `center_name` for that row (via
   `inputToColumns`'s `franchise_id: center`). This matches the client's
   stated direction (one authoritative Franchise ID) but is a one-way data
   change the first time each of those 3 locations is edited. Not blocked on;
   flagged for Zach per the spec's own assumption #3.

## Draft client-facing message

> Done — the Launch module's location form and pages now show a single
> **Franchise ID** field instead of the old "Center Name" + "Franchise ID"
> pair (same underlying value, just consolidated in the UI). The phone field
> is now labeled **Store Phone** everywhere it appears (the edit form and the
> location detail page). No data was changed or migrated — this was a
> display/label cleanup only. One heads-up: 3 existing locations
> (Lexington #1, Xavier, Downtown Cincinnati) had a "true" Franchise ID value
> that differed from their Center Name under the hood; that hidden value is
> no longer shown, and the next time someone edits and saves one of those 3
> locations, its Franchise ID will be overwritten to match what's now the one
> visible name. Let us know if any of those 3 need to keep their original
> Franchise ID instead — we can handle that as a one-off before it's edited.
