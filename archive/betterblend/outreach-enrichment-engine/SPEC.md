# Spec: betterblend / outreach-enrichment-engine

- Linear issue: https://linear.app/lysten/issue/LYS-415/enrichment-engine-port-contact-ledger-provider-interface-centralized
- Repo: ~/code/betterblend/platform · module: apps/outreach · tier: A
- Routing: clarity=med-high blast=med failure-cost=high → T3
- Branch: agent/betterblend-outreach-enrichment-engine
- Base: origin/main @ 980f37c

## Task

Port the enrichment engine behind a provider interface, writing to the new
org-scoped Contact ledger (`Contact` / `ContactLink` / `EnrichmentAttempt`)
instead of the deleted flat `Business` columns, and centralize polite scraping
into one shared module. This is audit §3 — "rebuild the shell, port the guts."
The guts are a do-not-lose list the issue carries verbatim; treat every item on
it as an acceptance criterion, not a suggestion. The engine must work on both
`Business` and `Event` targets.

## Verified facts (checked against origin/main during scoping)

- The port sources all exist: `lib/safeFetch.ts` (195 lines),
  `lib/pipeline/enrichment.ts` (553), `website-scraper.ts` (314),
  `deduplication.ts` (91), `apollo.ts` (107), `hunter.ts` (69),
  `email-utils.ts` (408).
- **There is NO safeFetch test suite anywhere** — not in this repo, not in
  `~/code/outreach-saas`. The issue's "safeFetch test suite ports green"
  criterion therefore means AUTHOR one, not port one.
- Politeness is genuinely the missing half: `safeFetch.ts` and
  `website-scraper.ts` contain zero robots.txt / rate-limit / CAPTCHA logic.
  Only `apollo.ts` and `hunter.ts` have 429 handling (2 hits each).
- The old engine's cooldown/ordering rides on `Business.contactQualityScore`
  (`enrichment.ts:379-389`: 7-day cutoff, `orderBy: { contactQualityScore:
  'asc' }`). **That column no longer exists** — nor do `ownerName`,
  `ownerNameSource`, `needsReview`, `email`/`ownerEmail`/`genericEmail` flat
  columns. Enrichment results have nowhere to go except the ledger.
- The ledger schema is authored and merged (LYS-411): `Contact` has
  `@@unique([organizationId, normalizedEmail])` and a `source` field whose doc
  comment already states the skip-if-present rule; `ContactLink` carries the
  fallback-chain `priority` (0 = primary) and exactly-one-of
  `businessId`/`eventId`; `EnrichmentAttempt` records per-target attempts with
  `source`, `attemptType`, `success`. Read the schema comments — they encode
  decisions.
- `app/api/admin/businesses/[businessId]/enrich/route.ts` is guard-swapped
  (LYS-493) but 500s at runtime because `enrichSingleBusiness` selects deleted
  columns. Making that route actually work is part of this task — it is the
  natural integration point for the ported engine.
- `lib/pipeline/enrichment.ts` imports dead functions from `lib/admin-db.ts`;
  your rewrite removes those imports from the files you own. `discovery.ts`
  also imports dead admin-db functions — that file is LYS-391 scope, leave it.
- `npx tsc --noEmit` in apps/outreach: **453 errors on this base.** Your
  touched files must reach zero and the total must be strictly lower.
- Root `gates.sh` runs the vitest suite (369 tests on base). Your tests run as
  a gate.

## The work

### 1. `safeFetch.ts` — port VERBATIM, then author its test suite

The issue calls this "the single most valuable file in the repo" (P1 security
commit c54b583). Port it byte-for-byte except import paths; if you believe a
line must change, stop and record why in SUMMARY.md rather than changing it
quietly. Author `tests/lib/safeFetch.test.ts` covering the documented
behaviours: IPv4 AND IPv6 private/loopback/CGNAT/IMDS blocking (169.254.169.254
and its IPv6 forms included), per-hop redirect re-validation (a public host
302ing to a private address is refused), the streamed body cap, and the
deadline. Mock DNS/fetch — no live network in tests. The file documents a known
DNS-rebind TOCTOU limit; assert what it DOES guarantee, and leave a comment
naming what it deliberately does not.

### 2. `lib/pipeline/politeFetch.ts` — the centralized politeness layer (new)

One module, wrapping `safeFetch`, consumed by every crawling component (the
website scraper here; LYS-400's scrapers later):

- **robots.txt**: fetched (via safeFetch) and cached per domain for the run;
  disallowed paths for our user agent are never requested. A robots fetch that
  itself fails open vs closed is a judgment call — pick, justify in a comment,
  and record in SUMMARY.md.
- **Per-domain spacing**: a minimum interval between requests to the same
  domain (constant, documented; concurrency across domains stays allowed).
- **Domain hard-stop**: a 403, 429, or CAPTCHA-shaped response marks the
  domain dead for the remainder of the run — no further requests to it; the
  batch continues with other domains. Record stopped domains in the attempt's
  `resultData`/`errorMessage` so the operator can see why coverage is partial.

The scraper must not be able to bypass this layer accidentally: after the port,
`website-scraper.ts` has no direct `safeFetch`/`fetch` call for page content —
everything routes through `politeFetch`.

### 3. Provider interface + the ported waterfall

An `EnrichmentProvider` interface with three implementations wrapping the
ported logic: `apollo`, `hunter`, `scrape`. Preserve, verbatim in behaviour:

- Waterfall ordering: **Apollo first; Hunter only if the target has a
  website; always scrape** for social/contact-form even when an email was
  already found.
- Apollo `TITLE_PRIORITY` ranking and its 429 handling.
- Hunter personal>generic preference and confidence handling.
- A provider with no API key configured is skipped, not an error (current
  behaviour — verify against source and preserve).
- Email extraction edge cases in the scrape path: Cloudflare `data-cfemail`
  XOR decode, JSON-LD recursive walk, junk-prefix filtering that spares real
  providers. `categorizeEmails` / `scorePersonalEmail` ranking survives and is
  what orders the fallback chain.

### 4. Ledger writer

Provider results land as `Contact` + `ContactLink` + `EnrichmentAttempt`, all
org-scoped:

- Upsert contacts on `(organizationId, normalizedEmail)`; email-less contacts
  (phone-only, contact-form-only) are distinct rows per the schema comment.
- **Skip-if-present / carried-in protection**: an existing linked contact
  (e.g. `source: 'usssa'` director, LYS-400) is NEVER overwritten or demoted
  by a later crawl. Enrichment adds; it does not replace. This is the
  do-not-lose item with a named client scenario — test it explicitly.
- `ContactLink.priority` encodes the fallback chain (0 = primary), ordered by
  the `scorePersonalEmail` ranking; ties by creation.
- `deduplication.ts` thresholds preserved for non-email matching: phone >
  non-generic-domain > nameSim>0.85 && addrSim>0.80 Levenshtein, with the
  GENERIC_DOMAINS exclusion.
- Every provider attempt writes an `EnrichmentAttempt` (success or failure),
  linked to the `PipelineJob` when one exists.

### 5. Cooldown + ordering, remapped onto the ledger

The semantics to preserve: a target enriched in the last 7 days is not
re-enriched, and the least-enriched targets go first. The old mechanism
(`Business.contactQualityScore`) is gone. Remap: cooldown from
`EnrichmentAttempt.createdAt` per target (that is what the table is for);
ordering from ledger coverage (targets with no live `ContactLink` first, then
weakest). Document the mapping where the constants live and record it in
SUMMARY.md — this is the one place you are translating a mechanism rather than
porting it, so show your reasoning.

### 6. Poisoned-connection recovery

Port the per-target `withTimeout` + `prisma.$disconnect()` recovery
(`enrichment.ts:416-464`) so one hanging site cannot wedge the batch loop.
Preserve the shape; test with a mocked hang.

### 7. Integration point

`enrichSingleBusiness` (or its successor) works against the new engine, and
`app/api/admin/businesses/[businessId]/enrich` returns real results for an
operator — closing the caveat LYS-493 shipped with. Mixed-batch entry
(Businesses + Events) is exposed as a library function for LYS-391's job
worker to consume; do NOT build the job worker or wire any cron.

## Definition of done (the issue's test criteria, made concrete)

- [ ] Enrichment on a mixed batch (Businesses + Events) writes deduped
      Contacts + prioritized ContactLinks + EnrichmentAttempts, all org-scoped
      (proven by tests over a mocked Prisma/fetch)
- [ ] A carried-in `usssa` director contact survives a crawl of the same
      target untouched — value, source, and priority all unchanged
- [ ] A robots-disallowed path is never fetched (fixture-driven test)
- [ ] A 429 on one domain halts that domain and the batch continues (test)
- [ ] `tests/lib/safeFetch.test.ts` exists and passes, covering the behaviours
      in §1
- [ ] `website-scraper.ts` cannot reach the network except through
      `politeFetch`
- [ ] `POST /api/admin/businesses/[businessId]/enrich` works end-to-end
      against the ledger (unit-tested with the fake-client/mock patterns)
- [ ] `npx tsc --noEmit` in apps/outreach: zero errors in touched files, total
      strictly below 453 (record both counts in SUMMARY.md)
- [ ] `./gates.sh` passes at the repo root (369 base tests + yours, none
      weakened or deleted)
- [ ] `/Users/zachburns/code/.worktrees/betterblend/outreach-enrichment-engine/.agent/SUMMARY.md`
      written: what changed, gate results, both tsc counts, the
      cooldown/ordering mapping rationale, any safeFetch deviation (should be
      none), assumptions beyond this spec, drafted share-with-client message.
      That path is the WORKTREE ROOT, spelled absolutely on purpose — your
      working directory is `apps/outreach`, and a relative `.agent/` lands
      there, where the completion watch never sees it.
- [ ] Final step, after everything above: **commit your work to the branch**
      (multiple commits are fine — this task has natural seams: safeFetch+tests,
      politeFetch, providers, ledger writer, integration). Confirm
      `git log --oneline origin/main..HEAD` shows your commits and the SUMMARY
      path above exists exactly as written, THEN run
      `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/outreach-enrichment-engine finished`
      (or `gates-failed`). A branch with uncommitted work is not done.
- [ ] STOP at the branch. Do not merge, do not push, do not deploy.

## Constraints

- Complete in a single pass; resolve ambiguity conservatively and record it in
  SUMMARY.md. Do not ask clarifying questions.
- Minimal diff outside `lib/pipeline/`, `lib/safeFetch.ts`, the enrich admin
  route, and `tests/`. Explicitly out of scope: `discovery.ts` and
  `google-places.ts` (LYS-391), Playeasy/USSSA adapters (LYS-392/400), all
  email SENDING code (`lib/gmail-auth.ts` etc. — blocked on LYS-484),
  `admin-db.ts` beyond your own files' imports, all pages/UI, middleware,
  `supabase/`.
- **No schema changes and no migrations.** The ledger is authored and merged.
  If a column you genuinely need is missing, stop and write it up in
  SUMMARY.md rather than authoring a migration.
- **Never accept Prisma's P4002 fix** (adding `"public"` to the datasource
  schemas proposes dropping the platform spine). You need no Prisma command
  beyond the generate that `pnpm install` runs.
- No live network calls in tests; mock fetch/DNS/Prisma. Follow the existing
  harness patterns in `tests/lib/` and `tests/api/`.
- Do not weaken or delete an existing test. If one genuinely conflicts, stop
  and write it up.
- If gates fail: fix from the output, retry ONCE, then stop and write it up.

## Canonical examples

- `lib/safeFetch.ts` — read its header comment fully before writing its tests;
  the documented guarantees are the test list.
- `lib/api-auth.ts` — the documentation register this repo expects on
  security-relevant modules; `politeFetch` deserves the same.
- `tests/lib/api-auth.test.ts` — the fake-client/mock harness style.
- `tests/api/admin-users.test.ts` (LYS-493) — route-level test shape for the
  enrich route.
- `prisma/schema.prisma` — the Contact/ContactLink/EnrichmentAttempt comments
  are load-bearing design notes, not decoration.

## Assumptions (made by the spec-writer — review these first)

1. "safeFetch test suite ports green" → no such suite exists in this repo or
   outreach-saas, so it is authored here from the file's documented
   guarantees. Recorded because the issue's wording implies porting.
2. Cooldown/ordering remapped onto `EnrichmentAttempt` + ledger coverage →
   the old mechanism's column was deleted by LYS-411, and `EnrichmentAttempt`'s
   own schema comment positions it as the attempt record. Semantics preserved,
   mechanism translated.
3. The enrich admin route becoming live is in scope → it is the engine's only
   current caller, LYS-493 explicitly deferred its 500 to "LYS-414/415
   territory," and leaving it broken would mean this ticket ships an engine
   with no proof it runs end-to-end.
4. Job-worker integration (PipelineJob claiming, cron) is NOT in scope → that
   is LYS-391's engine-rebuild work; this ticket exposes library functions.
5. Robots fetch failure defaults to fail-closed for the specific path only if
   the worker cannot find stronger precedent — left as the worker's documented
   judgment call per §2.
