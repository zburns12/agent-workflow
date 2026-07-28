# SPEC — Robust list intake: LLM normalizer + review-gate (ABS)

**Repo:** `~/code/abs/enrichmentPipeline` (monorepo, npm workspaces) · **Tier A** (client-facing intake)
**Branch:** `agent/abs-robust-intake` (already checked out at origin/main)
**Tier:** T3 (Opus). This is Tier-A client intake touching a prod schema — judgment work.

## Why (the bug this fixes)

A client uploaded `Erie Agent List_Pittsburgh_2.csv`. It is a **human-formatted vertical
"card" layout**, NOT tabular: each of 24 companies spans 4 rows in column 1 —
`company name` / `address + agent name` / `"X.XX miles" distance` / `phone` — with blank
separator rows. Header row is `Contact Information, Principal Agent, Email, Call, Mailing, Notes`.

The current intake (`packages/enrichment/src/fileReader.ts` → `readTable`/`detectColumns` +
`normalizer.ts` → `normalize`) assumes **one row = one company**. So it emitted **97 "contacts"**
from 24 real companies: 24 names + 25 address rows + 24 distance rows + 24 phone rows, each with
the column-1 value as `companyName`. The 24 real companies enriched fine (~22/24); the other 75
were garbage (addresses/distances/phones treated as company names). Enrichment yield was never the
problem — the intake produced a polluted record set.

**Secondary bug:** the file is latin-1/cp1252 with 120 `0xA0` (nbsp) bytes used as in-field
separators (`Suite 206␠Pittsburgh,␠PA␠15222`, agent `KEVIN␠BROWN`). `readArrays` reads it as
`fs.readFileSync(path,'utf8')`, so even the good rows get mojibake.

The client sample lives in prod Storage at
`list-uploads/b9aff08c-cb35-4332-908b-4208ed976167/Erie Agent List_Pittsburgh_2.csv`. A copy is at
`packages/enrichment/tools/` conventions if you add a fixture; if you can't reach Storage, hand-build
the fixture from the layout described above (24 companies, 4 rows each, blank separators, nbsp bytes,
latin-1). **This file is the canonical acceptance test.**

## Goal

Make intake robust to arbitrary file shapes with a human confirmation gate, in four ordered parts.
Ship all four on this branch. **Do NOT deploy, push, run any prod migration, or spend live
enrichment $ on real lists.** Stop at branch + preview + a drafted note for Zach.

---

### Part 1 — Encoding fix (`packages/enrichment/src/fileReader.ts`)

`readArrays` currently does `fs.readFileSync(filePath, 'utf8')` for CSVs. Change it to read the file
as a **Buffer**, detect encoding, and decode correctly:
- Honor a UTF-8/UTF-16 BOM if present.
- If the bytes are not valid UTF-8, decode as **windows-1252 (cp1252)** — superset of latin-1, correct
  for these client exports. (Node's built-in `TextDecoder('windows-1252')` handles this; no new dep.)
- After decoding, normalize ` ` (nbsp) and other non-breaking spaces to a regular space, and trim.
- Apply the same decode path to the XLSX branch only if relevant (XLSX is already unicode-safe via the
  `xlsx` lib — leave it, just handle the nbsp normalization on cell values).

Acceptance: the Erie addresses and agent names render with plain ASCII spaces, no `�`/mojibake.

### Part 2 — LLM normalizer (`packages/enrichment/src/llmNormalizer.ts`, NEW)

Reuse the existing Claude client — **do not add infra**:
- `packages/enrichment/src/ai.ts` exports `callClaude({ system, user, maxTokens, model, counter })`
  (defaults to `HAIKU = 'claude-haiku-4-5-20251001'`) and `parseJsonLoose(text)`.

Write `normalizeWithLLM(table: RawTable, counter?): Promise<NormalizedRecord[] | null>`:
- Serialize the raw grid (headers + rows, or the raw AoA) back to compact CSV/TSV text for the prompt.
- System prompt: "You are given a spreadsheet exported by a human. It may be tabular, or a vertical
  'card' layout where one company spans several rows, or category-grouped. Return STRICT JSON: an
  array of objects, ONE PER REAL COMPANY, `{companyName, address, city, state, zip, phone,
  contactName}`. Collapse multi-row blocks into one record. DROP rows that are only a distance
  ('0.16 miles'), a bare phone, a section header, or blank. Never invent companies. If unsure a row
  is a company, omit it." Include the schema and 1–2 few-shot examples (one tabular, one card layout).
- Parse with `parseJsonLoose`; validate each item has a non-empty `companyName`; map to
  `NormalizedRecord` (see `providers/types.ts`).
- **Fallback:** return `null` if `hasAnthropicKey()` is false or parsing fails, so callers fall back to
  today's heuristic path (`detectColumns`/`detectColumnsByContent` + `normalize`). Never throw the job.
- Gate behind env flag `ENRICH_LLM_NORMALIZE` (default OFF in code; will be set true in the worker env).

**Testing (no live LLM — you have NO Anthropic key in this env):** structure `callClaude` so it can be
injected/mocked (e.g. accept an optional `call = callClaude` param, or isolate the HTTP call behind a
seam). Write a **deterministic unit test** that feeds a representative *mocked* Claude JSON response for
the Erie card layout and asserts `normalizeWithLLM` → **24 clean records**, every `companyName` a real
agency, zero distance/phone/address-as-name rows, and that a malformed/empty LLM response makes it return
`null` (fallback path). Do NOT make a live API call. `gates.sh` has no TEST_CMD, so wire the test to run
manually (`npm run test -w @abs/enrichment` or a `tools/` probe) and document the exact command in SUMMARY.
The live Haiku run against the real Erie file is the orchestrator's verify step, not yours.

### Part 3 — Review-gate state machine (worker + schema)

Split the worker (`packages/enrichment/src/intake.ts` `processJob`) into two phases so a human confirms
the parsed records **before any enrichment $ is spent**:

- **Normalize phase** (on a `queued` job): download → `readTable` → if `ENRICH_LLM_NORMALIZE` try
  `normalizeWithLLM`, else heuristic `normalize` → store the candidate records and set:
  - new job status `awaiting_review`; new list status `awaiting_review`.
  - Store candidates as a `jsonb` column `candidates` on `enrichment_jobs` (array of the normalized
    records). No enrichment, no provider calls, no `contacts` rows yet.
- **Enrich phase** (on a job the confirm API has flipped to `queued_enrich`): read `candidates`
  (as edited/confirmed), run the EXISTING enrich loop + `contacts` insert + progress + finalize exactly
  as today, ending at list `ready`.

**Migration** — add `supabase/migrations/<timestamp>_intake_review_gate.sql`, **ADDITIVE ONLY**:
- `alter table enrichment_jobs add column candidates jsonb;`
- no destructive statements, no data backfill that drops rows, no `drop`/`truncate`.
- New status string values (`awaiting_review`, `queued_enrich`) — if status is a CHECK/enum, extend it
  additively; if it's free text, no DDL needed. Inspect `supabase/migrations/20260722000000_enrichment_jobs.sql`
  first and match its style.
- **DO NOT apply this migration to prod.** ABS migrations are manual/no-CI; Zach hand-applies after review.
  Just author the SQL and note it in SUMMARY.

### Part 4 — Preview/confirm UI

On the list detail page (`apps/web/app/lists/[id]/ListDetail.tsx`) and/or the lists directory status
mapping (`apps/web/app/lists/ListsDirectory.tsx`): when a list/job is `awaiting_review`, render the
`candidates` in an **editable table** (columns: companyName, address, city/state/zip, phone,
contactName), with:
- **Confirm & enrich** → new API route `apps/web/app/api/lists/[id]/confirm/route.ts` that writes the
  (possibly edited) candidate array back to `enrichment_jobs.candidates` and flips the job to
  `queued_enrich`. Reuse the service client (`@/lib/supabase/server`), guard on `NEXT_PUBLIC_UPLOAD_ENABLED`.
- Row **edit** and **delete** (drop a bad row before enriching).
- A count + a short "we detected N companies — review before enriching" line so Zach sees the shape.
- Update the upload flow copy minimally so users know a review step now precedes enrichment.

Match existing patterns in those files (server actions co-located, service-role client, the current
status badges in `ListsDirectory.tsx`). Keep it functional, not fancy.

---

## Acceptance / done-state

1. `gates.sh` at repo root is green: `~/code/abs/enrichmentPipeline/gates.sh` run **in this worktree**
   (lint @abs/web + tsc on both tsconfigs).
2. The deterministic (mocked-LLM) unit test passes: Erie card-layout fixture → **24 clean company
   records**, no garbage, and malformed-LLM → `null` fallback. Give the exact run command in SUMMARY.
   (No live API call — the orchestrator runs the real Haiku pass at verify.)
3. Encoding: Erie addresses/agent names decode cleanly (no mojibake).
4. The review-gate compiles end to end: normalize phase parks at `awaiting_review` with `candidates`
   populated; confirm API flips to `queued_enrich`; enrich phase reuses the existing loop. You do NOT
   need to run a live enrichment (costs money) — assert the state transitions and that the enrich phase
   reads `candidates`. If you exercise the worker, use `--once` and a NON-prod/local Supabase or a dry
   path; never hit prod with live provider calls.
5. Migration SQL authored, additive, NOT applied.

## Worker rules (follow exactly)

- If `gates.sh` fails, fix and retry **once**. If still red, stop and write the failure into SUMMARY.
- **HARD STOP:** never deploy, never push to main, never run the prod migration, never run live
  enrichment against prod. This is Tier-A — stop at branch + preview.
- Write `.agent/SUMMARY.md` at the worktree root: what changed (per part), gate results (paste the
  gates.sh tail), the exact command to run the normalizer fixture test + its output, any assumptions
  you made beyond this spec, the migration SQL you authored (and the reminder it's unapplied), and a
  drafted 2–3 sentence share-with-Zach note describing the new upload→review→enrich flow.
- Do not `git push`. Commit locally on `agent/abs-robust-intake` is fine.
