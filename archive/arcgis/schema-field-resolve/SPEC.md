# Spec: arcgis / schema-field-resolve

- Linear issue: https://linear.app/lysten/issue/LYS-468/derive-arcgis-field-names-from-the-layer-schema-instead-of-the
- Repo: `~/code/arcgis-sync` · module: repo root · tier: **A** (client production data pipeline; assigned by the orchestrator — this repo has no AGENTS.md, see assumption 1)
- Routing: clarity=high blast=high failure-cost=high → **T3** (Opus via Claude Code)
- Branch: `agent/arcgis-schema-field-resolve`
- Base: `ff577e0` (local `main`, 5 commits ahead of `origin/main` — see assumption 2)

## Task

Sheet-header → ArcGIS-field-name resolution currently runs off `FIELD_MAP` in
`src/lib/csv.ts`, one hardcoded table shared by all 22 syncing pairs. It does not
match the real layer schemas, so on Restaurant Depot 8 columns × 309 rows = 2,472
values are dropped on every run while the sync reports `success`. Replace that
single-table lookup with resolution against the **live layer schema** — which the
sync path already fetches via `getLayerFields` and threads into `addFeatures` as
`fields` — so that a layer whose field names already match the sheet needs no
configuration, and `FIELD_MAP` survives only as an override for genuine renames.
The full column-by-column evidence (which name the map sends vs. what each layer
actually has) is in the Linear issue description; read it before writing code —
it is the ground truth for your test fixtures.

Resolution order, per sheet header:

1. Exact match against the layer's field names, case-insensitive.
2. `FIELD_MAP` lookup — the override layer, for genuine renames
   (`Shopping Center` → `Shopping_Center`, `1 Mile Pop.` → `Pop_1Mi`).
3. Normalised header, matched case-insensitively against the layer's field names.
   ArcGIS's CSV-import normalisation is the rule to reproduce: every
   non-alphanumeric character becomes `_`, and a leading digit gets an `F`
   prefix (`# of Parking Spaces` → `F__of_Parking_Spaces`,
   `1 Mile Pop.` → `F1_Mile_Pop_`).
4. No match → drop, with the existing `unknown-field` warning.

Note that step 2 sitting *below* exact-match is deliberate and is the whole
reason this is safe to ship across 22 pairs: a layer that genuinely uses the
current mapped name keeps working, and the map can no longer misdirect a header
that the layer already has a home for.

## Definition of done

- [ ] The 8 Restaurant Depot columns in the issue's two tables resolve to the
      field names that layer actually has. Prove it with a unit test that uses a
      fixture schema built from the issue's tables (see assumption 3 — you cannot
      reach the live layer from here, and must not try).
- [ ] Demographic columns (`1 Mile Pop.`, `1 Mile Daytime Pop.`,
      `3 Mile Avg. HH Income`, …) still resolve via the `FIELD_MAP` override
      where the layer uses the short names, and via normalisation where it does
      not. Both cases covered by tests.
- [ ] Unit tests for the normaliser covering: spaces, `/`, `(`, `)`, `#`, `.`,
      leading digits, the trailing space in `"1 Mile Avg. HH Income "`, and the
      `ADelivery Condition` typo key.
- [ ] A test that pins the precedence order — specifically that an exact schema
      match beats a conflicting `FIELD_MAP` entry, since that is the behaviour
      protecting the other 21 pairs.
- [ ] `FIELD_MAP` retained, with a comment stating it is now an override layer,
      not the primary mechanism.
- [ ] `CLAUDE.md` updated: the `src/lib/csv.ts` bullet and the schema-coercion
      section should describe schema-first resolution.
- [ ] `./gates.sh` passes in the worktree. It was verified green on the base
      commit before you started, so any red is yours.
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, assumptions
      encountered beyond this spec, and a drafted share-with-client message
      (Tier A) describing the fix in the client's terms — columns that were
      silently blank in their layers will now populate.
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.
- [ ] Final step, after everything above: run
      `~/code/agent-workflow/phase2-kit/bin/announce-done.sh arcgis/schema-field-resolve finished`
      (or `gates-failed` if gates are still red after your one retry).

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the
  conservative judgment call and record it in `.agent/SUMMARY.md`.
- Follow `CLAUDE.md` (this repo has no AGENTS.md). Minimal diff: touch nothing
  unrelated to the task.
- **Do not "fix" the client's sheet-header oddities.** `ADelivery Condition` and
  the trailing space in `"1 Mile Avg. HH Income "` match the client's actual
  headers. CLAUDE.md says do not change them without confirming, and this task is
  not that confirmation. Your normaliser must handle them, not correct them.
- **No network calls.** `curl`/`wget` are denied by the permission envelope, and
  the ArcGIS and Google endpoints here are client production systems. Fixtures in
  `src/lib/__fixtures__/` are the entire test surface.
- Do not renumber, reorder, or delete fields in any layer. This task changes only
  which field name a value is *addressed to*.
- `convertToCSV` in `src/lib/csv.ts` is dead code (its only caller is its own
  test). Leave it alone — noting it in SUMMARY.md is enough. Deleting it is a
  separate task.
- Keep the resolver a pure function taking (headers, layer fields, override map).
  Purity is what makes the 22-pair blast radius testable.
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop
  and write what you tried and the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `src/lib/arcgis.ts:255` — `const mappedName = fieldMap[headers[i].trim()] ?? headers[i].trim()`
  inside `addFeatures`. This is the seam. `fields` (the live schema) is already a
  parameter of that function, so the resolver has everything it needs with no
  new plumbing through the call stack.
- `src/lib/coerce.ts` — the pattern to imitate for the new module: pure functions
  over `(values, LayerField[])`, every alteration emitting a warning rather than
  changing data silently, and a header comment explaining *why* the code exists
  with the incident that caused it. Its `SYSTEM_FIELDS` set is also the
  precedent for case-insensitive field-name comparison via `.toLowerCase()`.
- `src/lib/__tests__/coerce.test.ts` — test style and granularity to match.
- `src/lib/types.ts` — `LayerField` and `CoercionWarning` shapes; reuse the
  existing `unknown-field` warning kind rather than inventing a new one.
- `src/app/api/sync/execute/route.ts:105-124` — shows `getLayerFields` →
  `addFeatures(..., FIELD_MAP, ..., fields)`. Confirms both inputs are already
  co-located at the call site.

## Assumptions (made by the spec-writer — review these first)

1. **No AGENTS.md and no tier tag in this repo** (the routing rubric expects
   both) → assigned **Tier A** and pointed the worker at `CLAUDE.md` instead,
   because this is a client-facing production data pipeline writing to client-owned
   ArcGIS layers. Tier A is the conservative read; it costs only a stricter stop
   condition if wrong.
2. **`main` is 5 commits ahead of `origin/main`,** and the unpushed commits
   (`bd3f175`, `ff577e0`) are the coercion layer this task builds on — `dispatch.sh`
   bases worktrees on `origin/main`, which would have handed the worker a tree
   with no `getLayerFields` at all and made the task unimplementable → based the
   branch on local `main` (`ff577e0`) instead. **Needs Zach: push `main`,** or the
   eventual PR diff will carry those 5 commits.
3. **Acceptance criteria 1–3 in the issue require live verification** (0
   `unknown-field` warnings on a real Restaurant Depot sync; per-pair warning-count
   comparison across all 22 pairs before/after) which needs per-pair ArcGIS
   credentials from the client's master config sheet and a deployment → scoped the
   worker to fixture-based proof using the real field names the issue documents,
   and left live confirmation as Zach's preview step. **This is the one acceptance
   criterion gates cannot close** — the pipeline's normal "green gates → reviewable"
   signal is weaker than usual here.
4. **Where the resolver lives** was unspecified → new pure module rather than
   growing `csv.ts` (whose only other export is dead) or `arcgis.ts` (already 500+
   lines of transport). Follows the `coerce.ts` precedent of one concern per lib
   module.
5. **Scope of the 22-pair regression check** → the worker proves precedence by
   unit test rather than attempting to enumerate all 22 layers' schemas, which it
   cannot read. Exact-match-beats-override is the property that makes the other 21
   pairs safe, so testing that property is the strongest available substitute.
6. **`gates.sh` and `.claude/settings.json` did not exist** in this repo → the
   orchestrator generated both and committed them as `8f78da4`, separate from the
   task diff, verified green on `ff577e0`. **Needs Zach's review** — the gate set
   (`tsc --noEmit`, `next lint`, `vitest run`, `next build`) is inferred from
   CLAUDE.md's quick-commands, not declared by him.
