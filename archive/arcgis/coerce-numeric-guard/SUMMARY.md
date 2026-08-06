# Summary: arcgis / coerce-numeric-guard (LYS-471)

Hand & Stone Massage Spa's layer was emptied because `normalizeNumeric` stripped `$ , % \s`
**before** validating, welding `"1739, 2013, 3,500"` into `173920133500`. That passed the
digits-only regex, ArcGIS raised `Arithmetic overflow error converting expression to data type
int`, `rollbackOnFailure` killed the batch, and — since `/api/sync/execute` deletes before it
adds — the layer was left empty rather than stale. Both gaps the spec named are closed.

## What changed

**`src/lib/coerce.ts`** — the whole fix.

- `normalizeNumeric` now strips only *decoration*: a leading `$` (after an optional sign), a
  trailing `%`, surrounding whitespace. What sits between digits is evidence about whether this
  is one number at all, so it is validated instead of deleted.
- Two anchored patterns replace the old single regex:
  - `NUMERIC_VALUE = /^[+-]?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d*)?$/` — commas only in valid
    grouping positions, or no commas at all.
  - `NUMERIC_BARE_FRACTION = /^[+-]?\.\d+$/` — `.86`, preserving prior behaviour.
  Commas are removed only *after* the grouping has been proven valid.
- `INTEGER_RANGES` added: int16 for `SmallInteger`, int32 for `Integer`, and
  `MIN/MAX_SAFE_INTEGER` for `BigInteger`. A new `else if` branch in the numeric arm of
  `coerceAttributes` sits directly after the existing `not-integer` check and drops
  out-of-range values with the new `out-of-range` warning kind.
- Header comment names LYS-471 and the empty-layer consequence, matching the Restaurant Depot
  precedent.

**`src/lib/types.ts`** — `CoercionWarning["kind"]` gains `"out-of-range"`. `summarizeWarnings`
needed no change (it groups by `field|kind` generically) but is now tested with the new kind to
prove `not-numeric` and `out-of-range` on the same field group separately.

**`src/lib/__tests__/coerce.test.ts`** — 3 new describes, 15 new cases: the Hand & Stone cell
on both Integer and Double, thousands separators that must keep working (`1,250`, `67,235`,
`1,234,567`, `12,345.50`), malformed grouping rejected (`1739,2013`, `1,23,456`, `12,34`,
`1,2345`, `,250`, `1,250,`), internal whitespace rejected, surrounding whitespace still fine,
`$`/`%`/`-$`/`.86` decoration preserved, bare `-` `+` `.` `$` `%` and whitespace-only rejected,
per-type range bounds including exact boundaries and a negative underflow, Double left
unguarded, and a fractional out-of-range value reported as `not-integer` rather than
`out-of-range`.

**`src/lib/__tests__/arcgis.test.ts`** — one batch-level test through `addFeatures` with the
real incident shape: 56 rows, row 23 the offender. Asserts all 56 features are sent, row 23's
`Size` is `null`, the other 55 carry `1739`, and exactly one warning is raised. This is the
"other 55 rows still sync" bullet, proven at the request body rather than per-cell.

## Deviations from the spec's stated scope — read these

1. **`gates.sh` was already red on the base commit `ca3efe5`**, contrary to the spec's "green
   on the base commit, so any red is yours." `src/lib/__tests__/dashboard.test.ts:18` built a
   `SyncPair` fixture with `arcgisUsername` / `arcgisPassword`, fields removed from the
   interface by LYS-324/LYS-470. `tsc --noEmit` failed there, and since gates fail fast my
   tests never ran. Verified by `git stash && npx tsc --noEmit` on the clean base. I deleted
   the two dead properties — the aggregator only reads `name` and `enabled`, as that fixture's
   own comment says. Judgment call: reporting `gates-failed` on a pre-existing two-line break
   would have blocked a live-incident fix from shipping tonight. Flagging rather than hiding it.

2. **`scripts/diagnose-pair.mjs` updated to mirror the new rule.** Outside the spec's stated
   scope, but CLAUDE.md mandates keeping the `.mjs` duplicates in sync, and this one matters
   more than most: the script exists to *predict* sync failures, and left stale it would have
   reported Hand & Stone's cell as a valid integer while the sync blanked it. It gained the
   same `normalizeNumeric`, `INTEGER_RANGES`, and range check. Read-only script, not on any
   sync path.

3. **`CLAUDE.md` coercion section updated.** The rules table said `$`, `,`, `%`, whitespace
   stripped — now actively wrong and exactly the sentence a future session would use to
   reintroduce the bug. Added the LYS-471 incident paragraph, both new rules, the never-widen
   warning, and the two new table rows.

## Assumptions

- **Comma grouping validated, per the spec's assumption 1.** Malformed grouping is rejected
  rather than salvaged. `"1739,2013"` could conceivably mean `1739` — we do not guess.
- **`$` and `%` stripping narrowed to a leading `$` / trailing `%`.** Previously they were
  removed anywhere in the string, so `"1$2%3"` parsed as `123`. Strictly narrower, in the
  spec's required direction. `"-$12.50"` still works (the sign is preserved across the strip).
- **`"12."` still accepted** (`(?:\.\d*)?` allows the empty fraction), matching the old
  `\d+\.?\d*`. Not widened.
- **`BigInteger` capped at `MAX_SAFE_INTEGER`, not int64.** A JSON number carries 53 exact
  bits, so anything past that is already silently rounded before ArcGIS sees it. Rejecting is
  the honest bound. Narrower than int64 — again the safe direction.
- **No finite/range guard added for `Single`**, per the spec's assumption 3. A value beyond
  float32 range in a `Single` field remains possible; nothing in these sheets approaches it and
  `Double` covers the realistic range. Left alone deliberately, not overlooked.
- **Whitespace-only in a numeric field** (`"  "`) warns `not-numeric`, not `blank-non-nullable`
  — the blank check is `value === ""`, untouched. Pre-existing behaviour, now covered by a test.
- **No network verification.** Per the spec, no live layer was contacted. Fixtures and mocked
  `fetch` are the whole test surface; the orchestrator verifies against production after deploy.

## Gate results

`./gates.sh` — **all green** (after the fix in deviation 1).

```
==> typecheck (tsc --noEmit)     ok
==> lint (next lint)             ✔ No ESLint warnings or errors
==> unit tests (vitest run)      Test Files 9 passed (9) · Tests 175 passed (175)
==> build (next build)           ✓ Compiled successfully · 20/20 static pages
gates: all green
```

Base was 157 tests; 175 now (+18). No retry was needed for anything in the numeric change
itself — the only red was the pre-existing typecheck failure.

Stopped at the branch. Not merged, not pushed to main, not deployed.
