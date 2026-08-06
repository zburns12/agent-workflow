# Spec: arcgis / enabled-column-only

- Linear issue: https://linear.app/lysten/issue/LYS-470/enabled-still-requires-per-pair-credentials-that-no-longer
- Repo: `~/code/arcgis-sync` · module: repo root · tier: **A** (client production data pipeline; no AGENTS.md — follow `CLAUDE.md`)
- Routing: clarity=high blast=high failure-cost=high → **T3** (Opus via Claude Code)
- Branch: `agent/arcgis-enabled-column-only`
- Base: `49d9946` (+ `44e4f69`, an unrelated chore untracking `.agent/`)

## Task

Since the single-identity ArcGIS app-auth migration (LYS-324) the master config sheet's
per-pair `Username` / `Password` columns no longer authenticate anything — `getArcGISToken()`
takes no arguments and builds its token from `ARCGIS_CLIENT_ID` + `ARCGIS_CLIENT_SECRET` in
env. But those columns are still load-bearing as an on/off switch, and nothing says so.
Clearing them — a reasonable tidy-up, since they are plaintext passwords in a client-owned
spreadsheet — would silently disable every pair, reported as `skipped` rather than failed.

Zach has decided the new rule: **a pair is enabled by the `Enabled` column alone, and is
disabled when that column is absent.** Credentials stop gating anything.

Enablement becomes, in order:

1. The row must already survive the existing usable-target filter
   (`!sheetId || (!serviceUrl && !itemId)` → skip). Do not change that.
2. No `Enabled` / `Active` / `Sync` column found in the header → the pair is **disabled**.
3. Cell value (trimmed, case-insensitive) in `FALSE` / `NO` / `0` → **disabled**.
4. Blank cell → **disabled**. (New — see assumption 2.)
5. Anything else → **enabled**.

Read the Linear issue and its "Decision" comment before starting — that comment carries a
read-only audit of the live sheet which is your regression baseline.

## The coupling lives in THREE places — all must change

Changing only the first leaves the job half-done: a credential-less pair would pass the
dispatcher's `enabled` filter and then be rejected downstream at execute.

| site | what it does today |
| --- | --- |
| `src/lib/config.ts:156` | `isEnabled = !!username && !!password`, then consults `Enabled` only if creds are present |
| `scripts/lib/sync-cli.mjs:141` | the same logic, duplicated. `CLAUDE.md` states these must be kept in sync — the scripts are plain `.mjs` with no build step |
| `src/app/api/sync/execute/route.ts:35-41` | hard-validates `arcgisUsername` / `arcgisPassword`, returning `"Missing required fields: … arcgisUsername, arcgisPassword"` |

The sheet's credentials feed nothing else. `config.ts:140-141` are their only readers, and
`SyncPair.arcgisUsername` / `arcgisPassword` are consumed only by that execute-route
validation. The `username` references in `src/app/api/arcgis-oauth/callback/route.ts` and
`src/app/setup/arcgis-done/page.tsx` are the OAuth token's identity — unrelated to the sheet,
do not touch them. So the credential plumbing can come out cleanly; remove the fields rather
than leaving them populated and unread.

## Definition of done

- [ ] Enablement follows the five-step rule above, in both `src/lib/config.ts` and
      `scripts/lib/sync-cli.mjs`, with identical semantics.
- [ ] `/api/sync/execute` no longer rejects a pair for missing credentials. Its remaining
      required-field validation (name, sheetId, serviceUrl|itemId) stays.
- [ ] `SyncPair.arcgisUsername` / `arcgisPassword` removed, along with the parser reads that
      populate them, since nothing consumes them once the execute gate is gone. If you find a
      consumer I have missed, keep the field and say so in SUMMARY.md rather than
      half-removing it.
- [ ] **Regression baseline: exactly 22 pairs enabled, unchanged.** Verified by unit test
      against a fixture reproducing the live sheet's shape — some `TRUE` rows, many `FALSE`,
      no blank cells, and two `TRUE`-with-no-credentials rows that lack a usable layer target
      and so must stay excluded by the target filter, not by enablement.
- [ ] Unit tests for enablement: column absent → all disabled; blank cell → disabled;
      `FALSE`/`false`/`NO`/`no`/`0` → disabled; `TRUE`/`true`/`yes`/arbitrary text → enabled;
      `Active` and `Sync` header aliases still resolve; a row with `Enabled=TRUE` and no
      credentials → enabled (this is the behaviour change).
- [ ] `src/lib/config.ts`'s doc comment (currently lines 106-109) rewritten — it still says a
      pair is enabled by having Username and Password.
- [ ] `CLAUDE.md`'s master-config-sheet table updated: `Username` / `Password` are no longer
      "required (to enable)" and are no longer credentials. State plainly what they are now
      (unused by the sync) so the next reader doesn't reintroduce the coupling.
- [ ] `./gates.sh` passes in the worktree. Green on the base commit, so any red is yours.
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, assumptions beyond this spec,
      and a drafted note for Zach on whether the client should now be told to clear those
      plaintext credential columns — his call to make, not yours to action.
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.
- [ ] Final step, after everything above: **commit your work to the branch**, then run
      `~/code/agent-workflow/phase2-kit/bin/announce-done.sh arcgis/enabled-column-only finished`
      (or `gates-failed` if gates are still red after your one retry). A branch with
      uncommitted work is not done — there would be nothing to push.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the conservative
  judgment call and record it in `.agent/SUMMARY.md`.
- **Do not touch the usable-target filter** (`config.ts:151`). It is what currently keeps the
  two credential-less `TRUE` rows from syncing, and it is load-bearing for the "22 pairs
  unchanged" guarantee.
- **Do not change the `FALSE`/`NO`/`0` vocabulary.** The client's sheet uses `TRUE`/`FALSE`;
  widening or narrowing what counts as off changes which pairs sync.
- `scripts/lib/sync-cli.mjs` duplicates `src/lib/{config,arcgis}.ts` deliberately — plain
  `.mjs`, no build step. Keep both sides identical; do not attempt to unify them.
- **No network calls.** `curl`/`wget` are denied, and the Google/ArcGIS endpoints are client
  production systems. Fixtures in `src/lib/__fixtures__/` are the entire test surface. Do not
  try to read the live config sheet — the audit numbers you need are in the Linear comment.
- A sibling branch (`agent/arcgis-dashboard-enabled-filter`, LYS-469) is in flight and adds
  `enabled` to `PairStatus` in `src/lib/types.ts`. Different interface, same file — if you
  touch `SyncPair` there, keep the edit tight so the merge stays clean.
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop and write
  what you tried and the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `src/lib/config.ts:111-180` — `parseConfigRows`, the primary site. Note `findColumn`'s alias
  handling and the `cell()` trim helper; reuse both.
- `scripts/lib/sync-cli.mjs:111-158` — `readPairs`, the duplicate to keep in step.
- `src/app/api/sync/execute/route.ts:30-45` — the validation block to trim.
- `src/lib/__tests__/config.test.ts` — test style, and the existing config fixtures.
- `src/lib/__fixtures__/config-rows.ts` — where the regression fixture belongs.
- `src/lib/coerce.ts` — the house style for a header comment explaining *why* code exists,
  naming the incident. Do the same for the new enablement rule.

## Assumptions (made by the spec-writer — review these first)

1. **Credential fields removed rather than deprecated in place.** Nothing reads them once the
   execute gate is gone, and leaving populated-but-unread credentials in `SyncPair` is how
   this trap formed in the first place. Reversible; the sheet's columns themselves are
   untouched, so no client action is required for this to ship.
2. **Blank cell → disabled**, matching the "default to disabled" intent Zach chose. Free
   today: the live audit found zero blank cells. Forward-looking mirror risk worth knowing —
   a new row the client adds and leaves blank silently will not sync, and per LYS-469
   follow-up #2 an enabled-but-never-synced pair doesn't appear on the dashboard at all, so
   that silence would be invisible. Flagged, not solved here.
3. **The two `TRUE`-with-no-credentials rows stay off** because they lack a layer target, not
   because of enablement. Deliberate: it keeps the change a true no-op today, and it is why
   the target filter must not be touched. If someone later pastes a layer link into either
   row it will start syncing — correctly, per the new rule.
4. **Sheet columns not removed.** Whether to have the client clear those plaintext passwords
   is Zach's call and a client-communication decision, not part of this diff.
