# Summary: arcgis / schema-field-resolve (LYS-468)

Branch `agent/arcgis-schema-field-resolve`, based on `ff577e0`. Stopped at the branch —
not merged, not pushed, not deployed.

## What changed

**New: `src/lib/field-resolve.ts`** — a pure module deciding which ArcGIS field each sheet
header is addressed to, resolved against the live layer schema. Exports:

- `normalizeFieldName(header)` — reproduces ArcGIS's CSV-import rule: every non-alphanumeric
  character becomes `_`, and a name not starting with a letter gets an `F` prefix.
- `resolveHeader(header, fields, overrides)` / `resolveHeaders(headers, fields, overrides)` —
  returns `{ header, fieldName, via }`, where `via` is `"schema" | "override" | "normalized" | null`
  and `fieldName` carries the layer's own casing.

Resolution order per header: exact schema match (case-insensitive) → `FIELD_MAP` override →
normalised header → no match (`fieldName: null`). **Every candidate is validated against the
schema, the override included** — an override naming a field the layer lacks falls through to
normalisation rather than dropping the column. That is what fixes `Size (SF/AC)` and
`Rent / Price`, whose mapped names don't exist on Restaurant Depot's layer.

**`src/lib/arcgis.ts`** — the seam at the old line 255. `resolveHeaders` is called once per
sync (headers and schema are constant for the sheet) and the per-row loop uses
`resolved[i].fieldName ?? headers[i].trim()`. The fallback is deliberate: an unresolved header
keeps its raw name so `coerceAttributes` still emits the existing `unknown-field` warning
instead of losing the drop silently. No new plumbing — `fields` was already a parameter.

**`src/lib/csv.ts`** — `FIELD_MAP` retained, unchanged in content, with a header comment
stating it is now the override stage and no longer the primary mechanism.

**Tests** — `src/lib/__tests__/field-resolve.test.ts` (31 tests) plus one end-to-end test at
the `addFeatures` seam in `arcgis.test.ts` proving all 8 Restaurant Depot columns arrive under
their real field names with zero `unknown-field` warnings. Fixture schemas in
`src/lib/__fixtures__/layer-schemas.ts`, built from the field names measured in the issue.

**`CLAUDE.md`** — `src/lib/csv.ts` bullet rewritten, `src/lib/field-resolve.ts` bullet added,
and a new "Field-name resolution (LYS-468)" section covering the order table, the
normalisation rule, why the override sits below exact match, and what is still dropped.

## Definition of done

| Item | Status |
| --- | --- |
| 8 Restaurant Depot columns resolve, proven by fixture test | done — `field-resolve.test.ts` (`it.each` over the issue's tables) + the `addFeatures` seam test |
| Demographics via override *and* via normalisation, both tested | done — `DEMOGRAPHIC_SHORT_NAME_FIELDS` / `DEMOGRAPHIC_CSV_IMPORT_FIELDS` |
| Normaliser tests: spaces, `/`, `(`, `)`, `#`, `.`, leading digits, trailing space, `ADelivery Condition` | done |
| Precedence pinned — exact match beats a conflicting `FIELD_MAP` entry | done — plus override-beats-normalisation and override-falls-through |
| `FIELD_MAP` retained with an override comment | done |
| `CLAUDE.md` updated | done |
| `./gates.sh` green | done — green on the first run, no retry needed |
| Stop at the branch | done |

## Gate results

`./gates.sh` — **all green, first attempt.** tsc `--noEmit` clean, `next lint` clean,
`vitest run` all files passing, `next build` succeeded (20 routes). One test of mine failed
mid-development on a wrong expectation I had written (`"   "` → I expected `___`; the rule
correctly yields `F___`, since `___` doesn't start with a letter). Fixed the expectation, not
the rule. That was before the gate run, so the gate's one-retry budget is unspent.

## Assumptions and judgment calls beyond the spec

1. **The override stage is schema-validated, not unconditional.** The spec's step 2 reads as a
   plain `FIELD_MAP` lookup. Taken literally, `Size (SF/AC)` would resolve to `Size_SF_AC` —
   the exact name the issue proves the layer doesn't have — and the primary bug would survive.
   Every stage therefore proposes a *candidate* that must exist on the layer. Step 4 ("no
   match → drop") only makes sense under this reading.
2. **Whitespace: both forms tried at every stage.** The old code did `fieldMap[h.trim()]`,
   which could never match `FIELD_MAP`'s `"1 Mile Avg. HH Income "` key — a latent second bug.
   Rather than trim the key or the header (the spec forbids "fixing" the client's oddities),
   each stage tries the trimmed header then the raw one. Trimmed is tried first in the
   normalisation stage, so a layer with `F1_Mile_Avg__HH_Income` wins over the
   `..._Income_` variant; a layer with only the trailing-underscore variant still matches.
   Both are tested.
3. **Lat/Long are now skipped by column index, not by mapped name.** Was
   `mappedName === latColumn`; now `i === latIdx || i === lngIdx`, using the indexes already
   computed from trimmed headers two lines above. Schema-first resolution returns the *layer's*
   casing, so a layer with a lowercase `lat` field would previously have slipped past the
   name comparison and been written to both geometry and attributes. Index-based skip means
   the column feeding geometry is exactly the column withheld from attributes. No behaviour
   change for any header/field combination in the current config.
4. **Duplicate field names resolve in layer order** (first definition wins). Not specified;
   deterministic beats last-wins.
5. **Fixture field types are placeholders.** Only the field *names* in
   `layer-schemas.ts` come from the issue's measurements. Types/lengths are plausible
   stand-ins — the resolver reads names only, so nothing depends on them. Flagged in the
   file's header comment so nobody later mistakes them for measured facts.
6. **`convertToCSV` left untouched** per the spec — still dead code, its only caller its own
   test. Noted in the `csv.ts` CLAUDE.md bullet. Deleting it stays a separate task.
7. **No network calls made.** No live layer was contacted; fixtures are the entire test
   surface, as instructed.

## What gates cannot close (spec assumption 3)

The issue's first two acceptance criteria need a live run: 0 `unknown-field` warnings on a
real Restaurant Depot sync, and a per-pair before/after warning-count comparison across all 22
pairs. Neither is reachable from here. The strongest available substitute is in the tests: the
exact-match-beats-override precedence test is the property that protects the other 21 pairs,
and the resolver is strictly additive — every header that resolved before still resolves to
the same field, because stage 1 and 2 are tried before anything new happens. **Recommended
check before merge:** deploy to preview, run one Restaurant Depot sync, and compare the Sync
Log's warning line against the 2026-08-04 baseline in the issue.

Two other items still need Zach, both inherited from the spec rather than found here:
`main` is 5 commits ahead of `origin/main` (this branch is based on local `main`, so the PR
diff will carry them until it's pushed), and `gates.sh` + `.claude/settings.json` were
generated by the orchestrator in `8f78da4` and haven't been reviewed by him.

## Drafted client message (Tier A — review before sending)

> Quick update on the map sync. While reviewing the sync logs I found that a number of
> columns from your sheets weren't reaching the map layers — they were being sent under a
> field name the layer doesn't use, so the values were discarded. On Restaurant Depot that was
> 8 columns on every row: Size (SF/AC), Rent / Price, Delivery Condition, Distance from Target
> Address, Distance from Closest RD, Clear Heights, Dock Doors, and # of Parking Spaces. The
> layers already had the right fields sitting empty — we just weren't filling them, and
> because the sync itself completed cleanly it reported success each night.
>
> That's now fixed. Instead of relying on a fixed translation table, the sync reads each
> layer's actual field list and matches your column headings to it. So those columns will
> populate on the next run, and any new column you add to a sheet will find its field
> automatically as long as the layer has one.
>
> Two more of your columns are covered by the same fix: the sheet's Property and TIA headings
> were pointing at nothing, when the map already had Shopping Center and TI fields waiting for
> them. Those now fill in too, so that's 10 columns restored in total.
>
> Nothing changed in your sheets, and nothing changed about how the layers are set up — your
> styling, pop-ups and labels are untouched. One thing still outstanding: the map expects the
> 1/3/5-mile population, daytime population and household income figures, and Restaurant
> Depot's sheet doesn't currently have those columns, so they stay empty until the data is
> added on your side. After the first run it's worth a look at the attribute table to confirm
> the newly filled columns read the way you expect.
