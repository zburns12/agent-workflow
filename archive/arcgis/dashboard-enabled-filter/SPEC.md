# Spec: arcgis / dashboard-enabled-filter

- Linear issue: https://linear.app/lysten/issue/LYS-469/dashboard-counts-disabled-pairs-stale-failures-in-the-summary
- Repo: `~/code/arcgis-sync` · module: repo root · tier: **A** (client production data pipeline; no AGENTS.md — follow `CLAUDE.md`)
- Routing: clarity=high blast=low failure-cost=low → **T2** (Sonnet via Claude Code)
- Branch: `agent/arcgis-dashboard-enabled-filter`
- Base: `49d9946` (+ `e5d677f`, an unrelated chore untracking `.agent/`)

## Task

The dashboard reports `22 success / 2 failed`. Both failures are pairs that failed while
enabled and were afterwards switched to `FALSE` in the master config sheet's `Enabled`
column. They no longer sync, so the count is stale — it reads as two broken integrations
when nothing is broken. Read the Linear issue for the full cause analysis before starting.

`/api/logs` reads only the Sync Log tab and never the config sheet, so it has no idea what
is currently enabled. It aggregates every pair name that has ever appeared in the log
(`src/app/api/logs/route.ts:41-53`) and carries each one's last-ever status forward forever
(`route.ts:60-64`). Nothing ages a disabled pair out, because the log is append-only and
that pair never syncs again to overwrite its status.

Make the dashboard reflect current config: read the config alongside the Sync Log, exclude
pairs that aren't currently enabled from the `summary` counts, and keep them in the `pairs`
array marked as disabled. The ask is to remove the stale *failure*, not to hide the pair —
a pair that is switched off should be visibly switched off, not absent.

## Definition of done

- [ ] `summary.success` / `failed` / `skipped` count only currently-enabled pairs.
- [ ] Disabled pairs remain in the `pairs` array, carrying a flag that distinguishes them,
      and the UI shows that state rather than showing them as failed. Follow the existing
      visual language in `src/components/PairTable.tsx` — do not invent a new design system.
- [ ] A pair that appears in the Sync Log but has no row in the config at all (deleted) is
      treated the same as disabled, and does not throw.
- [ ] Counts for the enabled pairs are unchanged: the 22 live pairs must aggregate exactly
      as they do today.
- [ ] Unit tests for the aggregation: enabled+failed (counted), disabled+failed (not
      counted), disabled+success (not counted), in-log-but-not-in-config, and empty log.
- [ ] Dry-run mode still returns a coherent payload — `readConfig` has a dry-run guard, so
      check what it actually returns rather than assuming.
- [ ] `./gates.sh` passes in the worktree. It is green on the base commit, so any red is yours.
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, and assumptions beyond this
      spec. This change is internal-facing with no client-visible effect, so if a
      share-with-client message would add nothing, say that instead of padding one out.
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.
- [ ] Final step, after everything above: run
      `~/code/agent-workflow/phase2-kit/bin/announce-done.sh arcgis/dashboard-enabled-filter finished`
      (or `gates-failed` if gates are still red after your one retry).

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the conservative
  judgment call and record it in `.agent/SUMMARY.md`.
- **Do not change `parseConfigRows`' definition of `enabled`.** `src/lib/config.ts:156`
  computes it as `!!username && !!password` and only *then* consults the `Enabled` column.
  Those per-pair credentials no longer authenticate anything post-LYS-324 —
  `getArcGISToken()` takes no arguments and reads `ARCGIS_CLIENT_ID`/`ARCGIS_CLIENT_SECRET`
  from env — but they are still populated in the sheet, so `enabled` is correct today.
  Fixing that coupling is LYS-470 and is explicitly out of scope. Consume the flag; do not
  redefine it. If you think you have found a bug there, you have found LYS-470: note it in
  SUMMARY.md and move on.
- **No network calls.** `curl`/`wget` are denied. The ArcGIS and Google endpoints are client
  production systems. Fixtures in `src/lib/__fixtures__/` are the entire test surface.
- Reuse `readConfig` / `parseConfigRows`. Do not write a second config parser and do not
  duplicate the header-matching logic.
- Minimal diff: `/api/logs` and its aggregation, plus the smallest UI change that surfaces
  the disabled state. Nothing else.
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop and write
  what you tried and the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `src/app/api/logs/route.ts` — the file to change. `41-53` builds the per-pair map,
  `60-64` computes the summary.
- `src/app/api/dispatch/route.ts:22` — `pairs.filter((p) => p.enabled)`. The dispatcher
  already consumes exactly the flag you need; match how it obtains the config.
- `src/lib/google-sheets.ts` — `readConfig`, and the dry-run guard pattern every reader in
  this repo follows.
- `src/lib/types.ts` — `DashboardData`, `PairStatus`, `SyncPair`. Extend `PairStatus` rather
  than returning a parallel structure alongside it.
- `src/components/PairTable.tsx` — existing per-pair status rendering; the disabled state
  belongs in that same idiom.
- `src/lib/__tests__/config.test.ts` — test style and granularity to match.

## Assumptions (made by the spec-writer — review these first)

1. **"Remove failures" read as excluding from counts, not hiding rows.** Zach said remove
   "failures that are marked False", not remove pairs — so the pair stays visible with a
   disabled marker. Reversible, loses no information; hiding rows would make a switched-off
   integration invisible, which is a worse dashboard than one showing a stale failure.
2. **Config read added to `/api/logs`** rather than caching config or denormalising `enabled`
   into the Sync Log. Simplest correct option and the dashboard is low-traffic. The cost:
   `src/components/Dashboard.tsx:49` polls for ~45s after a dispatch, so this roughly doubles
   Sheets reads in that window. If that looks unacceptable once you see the code, say so in
   SUMMARY.md rather than inventing a cache.
3. **In-log-but-not-in-config treated as disabled**, not as an error. A deleted config row is
   a normal lifecycle event, and throwing would take the whole dashboard down over one stale
   log row.
4. **Tier A stop condition retained** even though this is an internal dashboard change with
   no write path to client data, because the repo itself is Tier A.
