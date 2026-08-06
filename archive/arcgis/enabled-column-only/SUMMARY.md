# Summary: arcgis / enabled-column-only (LYS-470)

Branch `agent/arcgis-enabled-column-only`. Gates green. Not merged, not pushed, not deployed.

## What changed

A pair is now enabled by the `Enabled` column alone. Credentials gate nothing.

**`src/lib/config.ts`** — enablement extracted into `isRowEnabled(enabledIdx, flag)`, with a
header comment naming LYS-324/LYS-470 and the failure mode (per `coerce.ts` house style). Rule:
column absent → disabled; blank cell → disabled; `FALSE`/`NO`/`0` (any casing) → disabled;
anything else → enabled. The `Username`/`Password` column lookups and cell reads are gone, as are
the `arcgisUsername`/`arcgisPassword` assignments. The usable-target filter (line 173) is
untouched. Doc comment rewritten: header list no longer names Username/Password, and now names
`Enabled` and its absent-means-off behaviour.

**`scripts/lib/sync-cli.mjs`** — identical `isRowEnabled` + `DISABLED_FLAGS`, same semantics, with
a "keep the two identical" pointer. Same removals. `node --check` clean.

**`src/app/api/sync/execute/route.ts`** — the credential half of the required-field gate removed;
`name`, `sheetId`, `serviceUrl|itemId` still enforced. Error string updated to match. A comment
says why there is no credential check, so it doesn't get "restored".

**`src/lib/types.ts`** — `SyncPair.arcgisUsername` / `arcgisPassword` removed. Edit is two
deleted lines inside `SyncPair`, well clear of `PairStatus`, so the LYS-469 merge stays clean.

**No consumer was missed.** After removal, `grep -rn "arcgisUsername\|arcgisPassword" src scripts`
returns nothing. The `username` references in `arcgis-oauth/callback` and `setup/arcgis-done` are
the OAuth token's identity and were not touched, as specified.

**`CLAUDE.md`** — config-sheet table: `Username`/`Password` collapsed to one row marked "no /
**Not read by anything**", stating plainly that they are dead columns and that clearing them is
safe. `Enabled` promoted to required with the full rule including blank → off and absent → all
off. The "Disabling a pair" paragraph rewritten into "Enabling / disabling", carrying the incident
(what clearing the columns would have done), an explicit "don't reintroduce a credential check",
and the two forward-looking consequences. Also fixed the auth-model paragraph, which still said
those columns "still gate `enabled`".

## Tests

`src/lib/__tests__/config.test.ts`, 34 config tests (150 repo-wide, all passing):

- `parseConfigRows — enablement`: column absent → all disabled; blank → disabled;
  `FALSE`/`false`/`False`/`NO`/`no`/`0`/`" false "` → disabled; `TRUE`/`true`/`yes`/`Y`/`1`/
  `active` → enabled; `Active` and `Sync` aliases resolve; `Enabled=TRUE` + no credentials →
  **enabled** (the behaviour change); credentials + `Enabled=FALSE` → disabled.
- `parseConfigRows — live sheet regression baseline`: **exactly 22 enabled**, plus three tests
  pinning *why* — the two Restaurant Depot rows are excluded by the target filter (they parse to
  nothing at all), the six credential-less syncing rows are enabled, and all 119 `FALSE` rows stay
  out despite having usable targets.
- Existing suite updated: `does not carry the sheet's credentials onto the pair`, and
  `derives 'enabled' from the Enabled column, not from credentials` (replaces the old
  credential-presence test).

`LIVE_SHAPE_CONFIG_ROWS` in `src/lib/__fixtures__/config-rows.ts` reproduces the audit from the
Linear Decision comment: 150 named rows, 31 `TRUE` / 119 `FALSE`, zero blank `Enabled` cells, 22
of the `TRUE` rows with usable targets, 18 rows with no credentials, and the two named Restaurant
Depot rows. Built with a small row generator rather than 150 literal arrays — the counts are the
point and they stay legible.

## Gate results

`./gates.sh` — **all green, first run, no retry needed.**

| gate | result |
| --- | --- |
| `tsc --noEmit` | pass |
| `next lint` | pass, no warnings |
| `vitest run` | 8 files, 150 tests, all pass |
| `next build` | pass, 20 routes |

## Assumptions and judgment calls beyond the spec

1. **Added an `Enabled` column to `VALID_CONFIG_ROWS`.** This fixture is not only a test input —
   `google-sheets.ts:29` returns it from `readConfig` in dry-run. Without the column the new rule
   makes every dry-run pair disabled, so a local dispatcher run would fan out to nothing and the
   dry-run path would stop exercising the sync at all. Rows set so the enabled set is unchanged
   (`Downtown Dallas`, `North Houston`, `West Campus`), keeping the existing assertions and
   `google-sheets.test.ts`'s `pairs[0].enabled === true` honest rather than adjusted-to-fit. I also
   flipped `West Campus` to have no credentials while staying enabled, so the dry-run fixture now
   encodes the new rule instead of merely tolerating it. `Old Dataset` stays disabled, but now
   because its cell says `FALSE`.
2. **Fixed two stale comments the spec didn't list.** `dispatch/route.ts:34-35` said "Each pair
   carries its own ArcGIS credentials; /api/sync/execute will generate its own token from them" —
   false since LYS-324 and precisely the misconception that formed this trap. Same for the
   `CLAUDE.md` auth-model line. Comments only, no behaviour.
3. **Kept `Username`/`Password` headers in the test fixtures.** The columns still exist in the
   client's sheet, so fixtures that include them are more faithful — and they now double as proof
   that the parser tolerates their presence without reading them.
4. Spec assumptions 1-4 reviewed and accepted as written; nothing contradicted them in the code.

## Risk

Verified no-op on the live sheet today: 22 enabled before, 22 after, pinned by test. The one
forward-looking change in behaviour is that a **new row left blank in `Enabled` will not sync** —
and per LYS-469 an enabled-but-never-synced pair doesn't render on the dashboard, so that silence
would be invisible. Documented in `CLAUDE.md`; worth pairing with the LYS-469 follow-up rather
than solving here.

---

## Drafted note for Zach — your call, not actioned

> **Should the client clear the `Username`/`Password` columns now?**
>
> As of this branch: yes, safely. Those columns are read by nothing. Clearing them no longer
> disables any pair, and ArcGIS auth has been env-level app credentials since LYS-324. Before this
> change, clearing them would have silently stopped all 22 syncs.
>
> The case for asking them to: they are **plaintext ArcGIS passwords sitting in a spreadsheet
> shared across their org**, for viewer accounts that still exist and still work. That's worth
> removing on its own merits, independent of this codebase.
>
> Two things to decide:
>
> 1. **Timing.** This must be deployed first. If they clear the columns while production is still
>    running the old parser, every pair goes dark and reports `skipped` — no errors on the
>    dashboard, no rows in the Sync Log. Verify the deployed commit with `/api/health` before
>    saying anything to them.
> 2. **Whether to raise it at all.** Telling them means explaining that we asked for credentials
>    we no longer use. Straightforward if framed as "the auth model improved — a single app
>    identity replaced 30 sets of per-pair credentials, so these can come out." The alternative is
>    to leave the columns alone and say nothing, which costs nothing technically but leaves
>    plaintext passwords in place.
>
> My read: worth raising, framed as the security tidy-up it is. Suggested wording — "The sync no
> longer uses the per-row Username/Password columns; ArcGIS access now runs through a single
> application credential on our side. You can safely delete the contents of those two columns. The
> `Enabled` column is what controls whether a row syncs." Deliberately not actioned here: it's a
> client-communication decision, and the sheet columns themselves are untouched by this diff.
