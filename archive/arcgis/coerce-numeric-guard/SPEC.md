# Spec: arcgis / coerce-numeric-guard

- Linear issue: https://linear.app/lysten/issue/LYS-471/hand-andamp-stone-layer-is-empty-lys-468-regression-coercion-turns-a
- Repo: `~/code/arcgis-sync` · module: repo root · tier: **A** (client production data pipeline; no AGENTS.md — follow `CLAUDE.md`)
- Routing: clarity=high blast=high failure-cost=high → **T3** (Opus via Claude Code)
- Branch: `agent/arcgis-coerce-numeric-guard`
- Base: `ca3efe5`

## Task — this is a live incident

**Hand & Stone Massage Spa's feature layer is empty right now.** 56 rows of client data are
missing from their map, and tonight's 08:00 UTC cron will fail identically unless this ships.
`/api/sync/execute` runs `deleteFeatures where=1=1` before `addFeatures`, so a rolled-back
batch doesn't leave stale data — it leaves none.

Sheet row 23, column `Size (SF/AC)`, contains `"1739, 2013, 3,500"` — a human-written list of
three candidate sizes. `normalizeNumeric` (`src/lib/coerce.ts:105`) strips `$`, `,`, `%` and
whitespace **before** validating:

```ts
const cleaned = value.replace(/[$,%\s]/g, "");
if (cleaned === "" || !/^[+-]?(\d+\.?\d*|\.\d+)$/.test(cleaned)) return null;
```

That welds three separate numeric tokens into the single digit-string `"173920133500"`, which
then passes the digits-only regex. The result is sent to an integer field, ArcGIS raises
`Arithmetic overflow error converting expression to data type int`, and — because
`rollbackOnFailure` defaults true — the entire batch fails.

The function's own comment states the correct intent: *"Anything left over that isn't a plain
number is reported, not guessed at."* Two gaps defeat it:

1. **Separator stripping runs before validation**, so multiple numbers become one.
2. **No range check.** `INTEGER_TYPES` is only tested with `Number.isInteger(n)`
   (`coerce.ts:161`) — never against the target type's actual capacity.

Either guard alone would have prevented this. Close both, so a bad cell degrades that one
value instead of destroying the run — which is what `coerce.ts` exists to do.

This was exposed, not caused, by LYS-468: `Size (SF/AC)` used to be dropped as `unknown-field`
and now correctly resolves to a real field. Do not touch field resolution.

## Definition of done

- [ ] `"1739, 2013, 3,500"` into any numeric field → not coerced, stored blank, warned. The
      other 55 rows still sync.
- [ ] **Thousands separators keep working**: `"1,250"` → `1250`, `"67,235"` → `67235`,
      `"1,234,567"` → `1234567`. This is the regression risk — the client types these
      routinely and they must not start failing.
- [ ] Malformed grouping rejected rather than salvaged: `"1739,2013"` (4-digit leading group)
      and `"1,23,456"` are not numbers.
- [ ] Internal whitespace between digit groups rejected: `"1739 2013"` is not a number.
- [ ] Existing presentation-stripping preserved: `"$12.00"` → `12`, `"43%"` → `43`,
      `" 1250 "` → `1250` (surrounding whitespace is fine; internal is not).
- [ ] **Range-checked per esri integer type** before sending, dropped with a warning when it
      won't fit: `esriFieldTypeSmallInteger` int16, `esriFieldTypeInteger` int32,
      `esriFieldTypeBigInteger` int64. Use a distinct warning kind (e.g. `out-of-range`) —
      "isn't a number" would be misleading for a value that is one.
- [ ] Non-integer numeric types (`Single`, `Double`) keep working unchanged. If you add a
      finite/range guard for `Single`, say so in SUMMARY.md; it is not required.
- [ ] `CoercionWarning` kind union extended, and `summarizeWarnings` still groups the new kind
      sensibly in the Sync Log line.
- [ ] Unit tests for every bullet above, plus empty/whitespace-only, a bare `"-"`, and a
      negative out-of-range value.
- [ ] `./gates.sh` passes in the worktree. Green on the base commit, so any red is yours.
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, assumptions beyond this spec.
      No client message needed — the orchestrator handles the incident comms.
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.
- [ ] Final step, after everything above: **commit your work to the branch**, then run
      `~/code/agent-workflow/phase2-kit/bin/announce-done.sh arcgis/coerce-numeric-guard finished`
      (or `gates-failed` if gates are still red after your one retry). A branch with
      uncommitted work is not done — there would be nothing to push.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the conservative
  judgment call and record it in `.agent/SUMMARY.md`.
- **Scope is `normalizeNumeric` and the numeric branch of `coerceAttributes`.** Do not touch
  field resolution (`field-resolve.ts`), the text-shortening path, date handling, or
  `neutralizeTagLike`. Minimal diff.
- **Never widen what counts as a number.** Every change here should make coercion *stricter*.
  A value we refuse to parse is stored blank and warned, which is safe; a value we parse
  wrongly can empty a client layer. When in doubt, reject.
- **Do not "fix" the client's sheet data or suggest editing it.** `"1739, 2013, 3,500"` is a
  legitimate thing for a broker to type in a size column. The system must tolerate it.
- **No network calls.** `curl`/`wget` are denied and these are client production systems.
  Fixtures in `src/lib/__fixtures__/` are the entire test surface. You cannot reach the live
  layer to confirm the fix — the orchestrator verifies against production after deploy.
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop and write
  what you tried and the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `src/lib/coerce.ts:100-110` — `normalizeNumeric`, the primary site.
- `src/lib/coerce.ts:156-168` — the numeric branch of `coerceAttributes`, where the range
  check belongs, alongside the existing `not-integer` handling it should sit next to.
- `src/lib/coerce.ts:52-64` — `NUMERIC_TYPES` / `INTEGER_TYPES`, and `shortType` for warning
  text.
- `src/lib/types.ts` — `CoercionWarning`, whose `kind` union needs the new member.
- `src/lib/__tests__/coerce.test.ts` — test style and granularity to match; it already covers
  `not-numeric` and `not-integer`, so follow that shape.
- The header comment on `coerce.ts` names the incident that caused the file to exist. Do the
  same for this rule: name LYS-471 and the empty-layer consequence.

## Assumptions (made by the spec-writer — review these first)

1. **Comma treated as a thousands separator only in valid grouping positions**
   (`\d{1,3}(,\d{3})*`), rather than stripped unconditionally. That is what distinguishes
   `"1,250"` from `"1739, 2013, 3,500"`. Rejecting malformed grouping is the conservative
   side of the trade: the value is warned and blanked, never guessed at.
2. **Out-of-range values dropped, not clamped.** Clamping would silently write a wrong number
   into the client's map, which is worse than a visible blank plus a warning.
3. **Range checks scoped to integer types.** The reported failure is int overflow, and Double
   covers the realistic range of everything else in these sheets. Single is left alone.
4. **Blast radius is one cell in one pair.** An orchestrator sweep of all 22 enabled pairs'
   sheets found exactly one out-of-int32 value — this one. You do not need to handle other
   pairs specially; you need the general rule to be right.
