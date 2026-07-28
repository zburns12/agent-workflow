# SUMMARY — Robust list intake: LLM normalizer + review-gate

Branch: `agent/abs-robust-intake` (committed locally; **not pushed**). No deploy, no
prod migration, no live enrichment was run. Stopped at branch + local verification.

All four parts of `.agent/SPEC.md` are implemented. No new dependencies. No auth /
session / payment / send-gating code touched.

---

## What changed, per part

### Part 1 — Encoding fix (`packages/enrichment/src/fileReader.ts`)
- `readArrays` now reads the CSV as a **Buffer** and decodes via a new `decodeBuffer()`:
  honors a UTF-8/UTF-16 BOM, else strict UTF-8, else **windows-1252 (cp1252)** when the
  bytes aren't valid UTF-8. Uses Node's built-in `TextDecoder` — **no new dependency**.
- New `normalizeSpaces()` maps ` ` (nbsp) / ` ` / ` ` → a plain ASCII
  space; applied to every cell in **both** the CSV and XLSX branches (XLSX stays
  unicode-safe via the `xlsx` lib, it just gets the nbsp cleanup).
- Result: Erie addresses/agent names decode with plain ASCII spaces, no `Â`/`�` mojibake.

### Part 2 — LLM normalizer (`packages/enrichment/src/llmNormalizer.ts`, NEW)
- `normalizeWithLLM(table, counter?, call = callClaude)` reuses the existing Claude
  client (`ai.ts`) — **no new infra**. Serializes the raw grid back to compact CSV,
  sends a system prompt + 1 tabular + 1 card-layout few-shot, and asks for **one record
  per real company**. The `call` param is the injectable seam for testing.
- Parsing: prompts for a `{"companies":[...]}` object (so `parseJsonLoose`, which
  narrows to `{...}`, works), with a bare-`[...]`-array fallback. Validates a non-empty
  `companyName` per item; drops the rest.
- **Fallback = `null`** (caller uses the heuristic path) when: no Anthropic key, the API
  call throws, or nothing parses into a valid record. **Never throws the job.**
- Gated behind `ENRICH_LLM_NORMALIZE` (`llmNormalizeEnabled()`, default OFF in code).
- Added `toCandidate()` / `candidateToRecord()` to bridge `NormalizedRecord` ⇄ the stored
  `CandidateRecord`. `NormalizedRecord` gained optional `phone?`/`contactName?` (additive).

**Assumption / minor deviation:** the spec says "Return … an array of objects" parsed
with `parseJsonLoose`. `parseJsonLoose` narrows to the outermost `{...}`, so a *bare
top-level array* would not parse. I prompt for `{"companies":[...]}` (a strict JSON
object wrapping the array) and also keep a bare-array fallback. Net behavior matches the
spec's intent (one clean record per company); only the JSON envelope differs.

### Part 3 — Review-gate state machine (`packages/enrichment/src/intake.ts` + migration)
- `processJob` split into **two phases**:
  - **normalize** (a `queued` job): download → `readTable` → `normalizeWithLLM` when the
    flag is on (else heuristic `detectColumns`/`detectColumnsByContent` + `normalize`) →
    store `candidates` (jsonb) → job `awaiting_review`, list `awaiting_review`. **No
    provider calls, no `contacts` rows, no enrichment $.**
  - **enrich** (a `queued_enrich` job the confirm API armed): read the confirmed
    `candidates`, rehydrate to `NormalizedRecord` (canonical `original` keyed by
    `companyName`/`city`), then run the **existing** enrich loop + `contacts` insert +
    progress + finalize → list `ready`. Loop body is byte-for-byte the prior logic.
- `claimJob` now claims `queued` **or** `queued_enrich` and returns the phase.
- `requeueStaleJobs` (crash recovery) requeues a stale `running` job to the **right**
  phase using the list status (`awaiting_review` list ⇒ back to `queued_enrich`; else
  `queued`), so a crashed enrich never re-normalizes/wipes confirmed candidates, and a
  crashed normalize never skips the review gate. Both phases are idempotent.
- Shared types (`packages/shared/src/index.ts`, additive): `ListStatus` += `awaiting_review`;
  `EnrichmentJobStatus` += `awaiting_review`, `queued_enrich`; new `CandidateRecord`;
  `EnrichmentJob.candidates`.

**Migration** — `supabase/migrations/20260724000000_intake_review_gate.sql`, **additive
only** (matches the drop-if-exists + recreate CHECK style of
`20260722120000_company_contact_selection.sql`). **NOT APPLIED** — Zach hand-applies
after review. Full SQL pasted at the bottom.

### Part 4 — Preview/confirm UI
- New `apps/web/app/lists/[id]/ReviewGate.tsx` (client): editable table (Company,
  Address, City/State/Zip, Phone, Contact) with per-row **edit** + **delete**, a count +
  "we detected N companies — review before enriching" line, and **Confirm & enrich**.
- New API route `apps/web/app/api/lists/[id]/confirm/route.ts`: writes the (edited)
  candidate array back to `enrichment_jobs.candidates` and flips the job to
  `queued_enrich`. Uses the service client; **guarded on `NEXT_PUBLIC_UPLOAD_ENABLED`**.
- `apps/web/app/lists/[id]/page.tsx` renders `ReviewGate` when `list.status ===
  'awaiting_review'` (via new `getListReview()` in `lib/lists.ts`).
- `ListsDirectory.tsx`: `Review` badge + `awaiting_review`/`queued_enrich` handling in
  `badgeKey`, sublines, and the poll predicate (polls `queued_enrich`, not
  `awaiting_review` which waits on a human). Upload copy updated to say a review step now
  precedes enrichment.

---

## Gate results (`./gates.sh` in this worktree)

```
── gate: lint ──
PASS
── gate: typecheck ──
PASS

── gates summary ──
lint: pass
typecheck: pass
```
(gates.sh has no TEST_CMD; the normalizer probe is run separately — below.)

## Normalizer fixture test — exact command + output

```
npm run test -w @abs/enrichment
```
Runs `packages/enrichment/src/llmNormalizer.test.ts` — no live API call (the Claude call
is injected as a mock; it also builds a cp1252 + nbsp Erie card-layout fixture on disk and
runs it through `readTable` to exercise Part 1). Output:

```
― Part 1: encoding (cp1252 + nbsp) via readTable ―
  ✓ fixture parses into the card grid (header + ~96 rows)
  ✓ address decoded without mojibake (no "Â")
  ✓ nbsp normalized to plain space
  ✓ address reads with ASCII spaces
  ✓ agent name decoded cleanly

― Part 2: normalizeWithLLM (mocked Claude) ―
  ✓ serialized grid included a real agency name
  ✓ serialized grid included a distance row
  ✓ returned a non-null result
  ✓ exactly 24 clean records (2 garbage entries dropped)
  ✓ every companyName is a real agency
  ✓ no distance-string company names
  ✓ no phone-string company names
  ✓ no empty company names
  ✓ contactName + phone carried through
  ✓ canonical original has companyName/city keys

― Fallback behavior (malformed / empty → null) ―
  ✓ malformed LLM response → null (fallback)
  ✓ empty companies array → null (fallback)
  ✓ null LLM response → null (fallback)
  ✓ thrown API error → null (never throws the job)

PASS — all assertions passed.
```

The live Haiku run against the real Erie file is the orchestrator's verify step, not this.

---

## Assumptions made beyond the spec
1. **JSON envelope**: prompt for `{"companies":[...]}` (object) rather than a bare array,
   so `parseJsonLoose` works; bare-array fallback retained. (Detailed in Part 2 above.)
2. **`NormalizedRecord`** gained optional `phone?`/`contactName?` (additive) so the LLM's
   contact/phone hints survive into the review UI; the heuristic path leaves them unset
   and the enrich waterfall ignores them.
3. **Candidate canonicalization**: both normalize paths store a uniform `CandidateRecord`
   shape; the enrich phase always reads `companyName`/`city` by fixed key. This drops the
   raw passthrough columns from `original`, which is safe because the worker writes
   `contacts` directly (no CSV round-trip that would need the raw columns).
4. **Crash recovery** uses list status to pick the requeue phase (no new column added).
5. Test lives at `src/llmNormalizer.test.ts` (so gates typecheck covers it) and is wired
   as `npm run test -w @abs/enrichment`; gates.sh `TEST_CMD` left empty as-is.

## Migration SQL (authored, **NOT applied** — Zach applies manually after review)

`supabase/migrations/20260724000000_intake_review_gate.sql`:

```sql
alter table public.enrichment_jobs
  add column if not exists candidates jsonb;

alter table public.enrichment_jobs
  drop constraint if exists enrichment_jobs_status_check;
alter table public.enrichment_jobs
  add constraint enrichment_jobs_status_check check (
    status in ('queued', 'running', 'succeeded', 'failed', 'awaiting_review', 'queued_enrich')
  );

alter table public.lists
  drop constraint if exists lists_status_check;
alter table public.lists
  add constraint lists_status_check check (
    status in ('enriching', 'ready', 'sending', 'complete', 'awaiting_review')
  );
```

---

## Note for Zach (upload → review → enrich)

Uploading a list now **parses** it first and parks it at **Awaiting review** — it no
longer jumps straight into (paid) enrichment. Open the list to see the detected companies
in an editable table, fix or delete any bad rows, and hit **Confirm & enrich**; only then
does the worker spend provider $ on exactly the rows you approved. With
`ENRICH_LLM_NORMALIZE=true` the parse uses a Haiku pass that correctly collapses messy
human layouts (like the Pittsburgh "card" file that used to explode into 97 junk rows)
into one clean record per company. **Two ops steps before this ships:** apply
`supabase/migrations/20260724000000_intake_review_gate.sql`, and set
`ENRICH_LLM_NORMALIZE=true` in the worker env.
