# Summary: arcgis / dashboard-enabled-filter

## What changed

**`src/lib/dashboard.ts` (new)** — `aggregatePairStatuses(logEntries, configPairs)`, a
pure function pulled out of `/api/logs`'s aggregation so it's unit-testable without
mocking Google Sheets. Builds the per-pair map exactly as before, but tags each
`PairStatus` with `enabled` (from a `Set` of currently-enabled config pair names) and
only counts `success`/`failed`/`skipped` into `summary` for pairs where `enabled` is
true. A log pair name absent from `configPairs` (deleted row) is simply not in the
enabled set — same code path as an explicitly disabled pair, no special-casing, no throw.

**`src/lib/types.ts`** — `PairStatus` gets one new field: `enabled: boolean`.

**`src/app/api/logs/route.ts`** — now reads `readConfig(CONFIG_SHEET_ID)` alongside
`readSheet(... "Sync Log!A:H")` (parallel `Promise.all`, matching how `dispatch/route.ts`
already obtains config), and delegates aggregation to `aggregatePairStatuses`. Also
folded the old "empty log → early return" branch into the general path (empty
`logEntries` already produces `pairs: []` / zeroed summary from the same function), which
shrinks the route to auth + fetch + parse + delegate.

**`src/components/PairTable.tsx`** — added a `disabled` entry to the status-badge style
map (same neutral gray as `unknown`) and pass `pair.enabled ? pair.lastStatus : "disabled"`
into `StatusBadge`. A disabled pair now visibly reads "disabled" instead of carrying
forward whatever it last synced as.

**`src/components/ErrorPanel.tsx`** — the red "N Failed Pairs" banner filtered only on
`lastStatus === "failed"`, so a disabled pair's stale failure would still have surfaced
there even after the summary-count fix. Added `&& p.enabled` to the filter. This file
wasn't named in the spec's canonical-examples list, but leaving it alone would have left
the exact symptom from the Linear issue (a switched-off pair rendered as an active
failure) visible in the most prominent part of the dashboard — the spec's DoD item 2
("the UI shows that state rather than showing them as failed") reads as covering
wherever "failed" is surfaced, not just `PairTable`. One-line change, no new design
system.

**`src/lib/__tests__/dashboard.test.ts` (new)** — covers all five DoD cases: enabled+failed
(counted), disabled+failed (not counted, stays in `pairs`), disabled+success (not
counted, stays in `pairs`), in-log-but-not-in-config (treated as disabled, doesn't throw),
and empty log (zeroed summary, empty `pairs`). Also added a mixed-pairs case (regression
guard for "enabled-pair counts stay exactly as today") and a multi-sync case (only the
newest entry per pair counts, matching pre-existing behavior).

## Gate results

`./gates.sh` — all green (typecheck, lint, 147 unit tests across 9 files, `next build`).

## Dry-run check (DoD item)

Ran `readConfig`/`readSheet` under `DRY_RUN=true` through `aggregatePairStatuses` by hand
(scratch test, not committed). Confirmed: no throw, and the payload shape is sane —
`configPairs` correctly parses `VALID_CONFIG_ROWS` (3 enabled, 1 disabled), and the
"log" fed to the aggregator is the fixture data as it comes back from `readSheet`.

Pre-existing quirk, **not caused by this change**: `readSheet`'s dry-run guard returns
`SAMPLE_SHEET_DATA` (a generic data-sheet fixture) for *any* range, including
`"Sync Log!A:H"` — so in dry run, the "log entries" fed to the aggregator are actually
`["Active","Dallas","Uptown",...]`-shaped data-sheet rows misread as
`[timestamp, pairName, status, ...]`. The resulting fake pair names ("Dallas",
"Houston") don't match any real config pair name, so they're marked `enabled: false`
and excluded from the summary — coherent, not a crash, but not a meaningful dry-run
demo of this feature either. Flagging rather than fixing: it's a general dry-run
fixture-fidelity gap in `readSheet`, unrelated to the enabled-filter logic, and touching
it would exceed the "smallest UI/aggregation change" instruction.

## Assumptions / judgment calls beyond the spec

1. Extracted the aggregation into `src/lib/dashboard.ts` rather than testing
   `route.ts` directly — matches this repo's existing pattern (`config.ts` /
   `coerce.ts` as pure, unit-tested libs; routes stay thin). Not explicitly requested,
   but the DoD requires unit tests for the aggregation, and route handlers here aren't
   set up for handler-level testing (no existing precedent, no test-request harness).
2. Fixed `ErrorPanel.tsx` in addition to `PairTable.tsx` (see above) — judged necessary
   to actually satisfy "the UI shows that state rather than showing them as failed,"
   since the failed-pairs banner is the more visible surface for exactly this bug.
3. Did not add a `configStatus` timestamp or "last known before disabled" field — the
   spec's DoD only asks for a flag distinguishing disabled pairs, and `lastStatus` /
   `lastRun` already preserve the historical data; `enabled` is the minimal addition
   that satisfies "extend `PairStatus` rather than a parallel structure."
4. Left `parseConfigRows`'s `enabled` definition (creds-then-Enabled-column) untouched
   per the explicit constraint — confirmed nothing in this change second-guesses it.
   That coupling is LYS-470, not touched here.
5. No client-visible effect and no share-with-client message: this is an internal
   dashboard-accuracy fix with no data-pipeline or client-facing behavior change.

## Not done / out of scope

- LYS-470 (per-row `Username`/`Password` no longer meaning anything post-app-auth) —
  noted, not touched, per the spec's explicit exclusion.
- The dry-run `readSheet` range-fidelity gap noted above — flagged, not fixed.
