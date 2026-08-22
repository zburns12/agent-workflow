# Spec: ABS / gov-entities

- Linear issue: https://linear.app/lysten/issue/LYS-504/government-entities
- Repo: ~/code/abs/enrichmentPipeline · module: repo root (work confined to `packages/enrichment`) · tier: A
- Routing: clarity=med blast=med (Tier-A repo, but isolated to the enrichment package; no deploy surface) failure-cost=high (no test runner — wrong contacts pass gates silently) → **T3** + Codex review
- Branch: agent/abs-gov-entities

## Task

Make the enrichment pipeline find the right decision-maker for government entities. Per the capture: a county (e.g. Hughes County, OK) needs a county commissioner; a village/town/city needs an administrator, administrative assistant, or mayor. The artifact is a 203-row Oklahoma prospecting list attached to the Linear issue (saved at `packages/enrichment/intake/lys504_ok_gov_entities.csv` — Company + State only, dominated by volunteer fire departments plus towns, counties, utility authorities, and economic-development districts). Today the pipeline has zero government awareness: every contact-producing provider (Firecrawl, Hunter) is gated behind a Google-Places-supplied website, which on the comparable `taylor_oh_decommission` government list yielded domains for only 43/121 records and 34% any-email coverage; the only role-targeting provider, `nameFinder.ts`, searches for "owner OR CEO OR president" — vocabulary that cannot match a mayor or commissioner. Deliverable: (1) a government entity-type classifier, (2) a government decision-maker provider modeled on `nameFinder.ts` (Brave search + Claude, so it does NOT depend on the Google Places domain gate) with a role vocabulary mapped by entity type, (3) wiring + output columns, and (4) a small measured probe on the attached list proving the improvement, with results in a report.

Role map (entity type → accepted titles, in preference order):

- county → county commissioner, county clerk, county administrator
- city/town/village → city/town administrator or manager, mayor, clerk/administrative assistant
- fire department / fire district → fire chief, assistant chief, board president
- utility/authority/EDD/special district → general manager, executive director, board chair
- unclassified government → most senior local administrator (nameFinder's existing "local decision-maker" rule)

## Definition of done

- [ ] `packages/enrichment/src/govEntities.ts` (or similar): a pure classifier from company name → entity type (`county | municipality | fire | special_district | none`), shaped like `sharedDomains.ts` (module-level data, single exported predicate/function). Handles the naming patterns in the artifact: "X COUNTY", "CITY OF X" / "TOWN OF X" / "X TOWN HALL", "VOL FIRE" / "VOLUNTEER FIRE" / "FIRE DEPT" / "FIRE DISTRICT", "AUTHORITY" / "DISTRICT" / "PUBLIC UTILITIES".
- [ ] `packages/enrichment/src/providers/govContactFinder.ts`: sibling of `nameFinder.ts` — Brave query + Claude extraction using the entity-type role vocabulary above, same confidence gate, same "never overwrite an existing contact" trigger gate, its own counter labels for cost measurement, missing API key = skip not error. Include an `is_local_decision_maker`-style acceptance boolean independent of confidence (the known failure mode from `output/apollo-free-probe.md` line ~105: the confidence gate does not encode "local").
- [ ] Wired into the waterfall in `src/enrich.ts` (PROVIDERS table, describeResult, enrichRecord), gated to records the classifier marks as government. Non-government records take the exact same path as today — zero behavior change for commercial lists.
- [ ] Output columns (`gov_*`: entity type, name, title, confidence, accepted) added in BOTH `src/output.ts` `ENRICHED_HEADERS` + `recordResultToEnrichedRow` AND `src/enrichedCsv.ts` `ENRICHED` set — these are a two-place contract; editing one silently breaks the header split in `buildList`. Merge into the `toCompany` bestContact priority chain following the nameFinder merge as the model.
- [ ] Probe: run the pipeline over the FIRST 25 ROWS ONLY of `intake/lys504_ok_gov_entities.csv` (`--limit 25`; do NOT run the full 203-row file — live API spend needs Zach's approval). Report classifier coverage, gov-contact hit rate, and any-contact rate vs the taylor_oh baseline (42% any-contact-name) in a short report at `packages/enrichment/output/lys504_gov_probe.md` (gitignored — fine) with the headline numbers copied into SUMMARY.md.
- [ ] `./gates.sh` passes in the worktree (run from repo root).
- [ ] `/Users/zachburns/code/.worktrees/abs/gov-entities/.agent/SUMMARY.md` written: what changed, gate results, probe numbers, assumptions encountered beyond this spec, and a drafted share-with-client message. That path is the WORKTREE ROOT, spelled absolutely on purpose — a relative `.agent/` from your module cwd lands where the orchestrator's completion watch never sees it (LYS-493).
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.
- [ ] Final step, after everything above: **commit your work to the branch**, then run `~/code/agent-workflow/phase2-kit/bin/announce-done.sh abs/gov-entities finished` (or `gates-failed` if gates are still red after your one retry). A branch with uncommitted work is not done (LYS-482). Before announcing, confirm both halves yourself: `git log --oneline` shows your commit(s), and the SUMMARY.md path above exists exactly as written.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the conservative judgment call and record it in .agent/SUMMARY.md.
- Follow AGENTS.md. Minimal diff: touch nothing unrelated to the task.
- Do NOT commit anything under `**/data/`, `**/intake/`, `**/output/`, or generated `**/ui/` artifacts — real client PII, gitignored on purpose. The probe report stays in output/ (uncommitted); only its headline numbers go into SUMMARY.md.
- Do NOT run the pipeline against the full input file — `--limit 25` max while iterating AND for the final probe (Google Places/Firecrawl/Hunter cost real money per call).
- Do NOT add new dependencies. Brave + Anthropic are already wired (see nameFinder.ts); if a key is missing, the provider skips — never errors.
- Do NOT touch auth, migrations under `supabase/`, `apps/web/middleware.ts`, or SendGrid live-send gating. No `apps/web` changes at all — this task is `packages/enrichment` only.
- Do NOT change the shared `contacts[]` shape in `providers/types.ts` (adding per-person phone is a known gap but out of scope — note it in SUMMARY.md if it hurts).
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop and write what you tried and the remaining failure to .agent/SUMMARY.md.

## Canonical examples

- `packages/enrichment/src/providers/nameFinder.ts` — THE template: Brave query builder, role-specific Claude prompt, confidence gate, trigger gate that never overwrites existing names, counter labels, `toEnrichmentResult` projection. Clone its structure with government vocabulary.
- `packages/enrichment/src/sharedDomains.ts` — the shape for the classifier: module-level data, single exported function.
- `packages/enrichment/src/enrich.ts` — PROVIDERS table, describeResult switch, enrichRecord waterfall + gating, RunFlags.
- `packages/enrichment/src/output.ts` + `src/enrichedCsv.ts` — the two-place column contract and the bestContact merge chain.
- `packages/enrichment/tools/nameFinderProbe.ts` + `output/apollo-free-probe.md` — the probe pattern and report format.
- `packages/enrichment/output/taylor_oh_decommission_clean_summary.txt` — the "before" baseline for government lists.

## Assumptions (made by the spec-writer — review these first)

1. "Look into how to better enrich" → chose implement-and-measure (classifier + provider + 25-row probe) over a research memo, because the capture attached a real list waiting to be enriched and the repo already has the exact provider pattern to extend.
2. The capture's examples cover only counties and municipalities, but the artifact is ~80% volunteer fire departments → extended the role map to fire chiefs and special-district GMs/directors rather than leaving most of the list unclassified.
3. Full 203-row enrichment run NOT included → probe capped at 25 rows because AGENTS.md forbids full-file runs and live API spend on the full list should be Zach's call after reviewing probe hit rates.
4. New provider uses Brave+Claude (nameFinder pattern), not the Google Places → Firecrawl chain → chose this because the domain gate is the measured bottleneck on government lists (37% website rate); a search-based provider sidesteps it.
5. No schema/Supabase changes → gov contact flows through the existing bestContact merge into the existing contact columns; `gov_*` CSV columns are additive only.
6. Per-person phone stays out of scope (known `contacts[]` gap) → smallest reasonable diff; noted for a follow-up.
7. Customer = ABS itself (single-customer product) → no customer prefix needed in the share message.
