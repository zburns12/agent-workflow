# LYS-415 — Enrichment engine: port, provider interface, Contact ledger, centralized politeness

Branch: `agent/betterblend-outreach-enrichment-engine` · Base: `origin/main` @ `980f37c`
Module: `apps/outreach` · No schema changes, no migrations, no Prisma commands run.

---

## Gate results

| Gate | Result |
|---|---|
| `./gates.sh` (repo root) | **PASS** — exit 0 |
| `pnpm lint` | pass |
| `pnpm typecheck` | pass |
| `outreach-schema` | pass |
| `pnpm test` | pass |

| tsc (`npx tsc --noEmit` in `apps/outreach`) | Count |
|---|---|
| Baseline on `origin/main` @ `980f37c` | **453** |
| After this change | **425** |
| **Errors in any file I created or modified** | **0** |

The 28-error reduction is `lib/pipeline/enrichment.ts` going from 28 errors to 0. The 425 that
remain are the untouched LYS-413/414 call sites (`lib/db.ts` 51, `lib/admin-db.ts` 31, `app/**` 66,
etc.) plus the 6 in `lib/pipeline/discovery.ts`, which is LYS-391 scope and explicitly out of scope
here.

| vitest | Files | Tests |
|---|---|---|
| Baseline | 33 | 369 |
| After first round | 39 | 622 |
| After audit round 1 | 39 | 638 |
| After audit round 2 | 39 | **650** |

281 tests added across 6 new files. **No existing test was weakened, skipped or deleted.**

> Two cross-vendor audit rounds ran against this work, 4 findings each, all real. They are
> fixed and documented in the **Fix round** sections at the end of this file — read those too.

---

## What changed

### New files

| File | Purpose |
|---|---|
| `lib/pipeline/politeFetch.ts` | The centralized politeness layer: robots.txt, per-domain spacing, domain hard-stop. Wraps `safeFetch`. |
| `lib/pipeline/providers/types.ts` | `EnrichmentProvider` interface, `EnrichmentTarget`, `ProviderContact`/`ProviderOutcome`, `WaterfallState`. |
| `lib/pipeline/providers/apollo-provider.ts` | Adapter over the untouched `apollo.ts`. |
| `lib/pipeline/providers/hunter-provider.ts` | Adapter over the untouched `hunter.ts`. |
| `lib/pipeline/providers/scrape-provider.ts` | Adapter over `website-scraper.ts` + the fallback-chain ranking. |
| `lib/pipeline/providers/index.ts` | `DEFAULT_PROVIDERS` — the waterfall, in order. |
| `lib/pipeline/contact-ledger.ts` | The ledger writer: `Contact` + `ContactLink`, skip-if-present, priority chain, `coverageScore`. |

### Rewritten

- **`lib/pipeline/enrichment.ts`** — the engine. Works on `Business` **and** `Event`. Batch
  selection (cooldown + ordering), per-target waterfall, `EnrichmentAttempt` per provider,
  poisoned-connection recovery, `PipelineJob` progress. Removed the dead `lib/admin-db.ts` imports
  (`updateJobProgress`, `updateTerritoryStats`); job progress is now written directly against the
  `PipelineJob` model. `discovery.ts`'s admin-db imports were left alone (LYS-391).
- **`app/api/admin/businesses/[businessId]/enrich/route.ts`** — returns real results again. The
  response now carries the target's ledger (`contactLinks` in fallback-chain order, with contacts)
  plus recent attempts, instead of contact columns LYS-411 deleted.

### Minimally modified

- **`lib/pipeline/website-scraper.ts`** — every page fetch now goes through a `PoliteSession`.
  Signature change: `scrapeBusinessWebsite(url, session)`, `fetchPage(session, url, timeout)`.
  `ScrapeResult` gained `pagesFetched` and `skippedPages`.
- **`lib/pipeline/email-utils.ts`** — one line: `scorePersonalEmail` is now exported. No behaviour
  change. The ledger writer needs the same numbers `categorizeEmails` sorts by, because that
  ranking is what orders `ContactLink.priority`.

### Untouched, as required

`lib/safeFetch.ts`, `lib/pipeline/apollo.ts`, `lib/pipeline/hunter.ts`,
`lib/pipeline/deduplication.ts`, `lib/pipeline/scoring.ts`, `lib/pipeline/normalize.ts`,
`lib/pipeline/similarity.ts`, `lib/pipeline/discovery.ts`, `lib/pipeline/google-places.ts`,
`prisma/schema.prisma`, `prisma/migrations/*`, `lib/admin-db.ts`, all pages/UI, middleware,
`supabase/`, all email-sending code.

---

## safeFetch: zero deviation

`lib/safeFetch.ts` is **byte-for-byte unchanged**. `git diff` does not list it. It already existed
in this repo, so there was nothing to port — the work was authoring its first test suite.

`tests/lib/safeFetch.test.ts` — 73 tests, no live network or DNS (`node:dns/promises` mocked,
`fetch` replaced per test). Covers: scheme refusal; unparseable URL; DNS failure; 18 blocked IPv4
ranges including `169.254.169.254` and both CGNAT/`172.16-31` boundaries; 9 allowed IPv4 addresses
sitting just outside each blocked range; 13 blocked IPv6 forms including `::ffff:169.254.169.254`
and `fd00:ec2::254`; bracket stripping on `https://[::1]/`; per-hop redirect re-validation (public
→ metadata, relative Location, three-hop re-resolution, `redirect: 'manual'`); redirect exhaustion;
streamed body cap with cancellation, plus the exact-at-cap and multi-chunk cases; the shared
deadline shrinking per hop; transport errors; and every non-2xx collapsing to `null`.

**Deliberately not asserted:** the DNS-rebind TOCTOU window the file's header documents. `safeFetch`
resolves, checks, then hands the URL to `fetch`, which resolves again inside undici. Closing that
needs a custom undici dispatcher. It is an accepted documented limit, and the suite says so in a
comment rather than pinning a bug in place.

### One finding worth your attention (not fixed here, by design)

`safeFetch` collapses **every** non-2xx response and every network error into a single `null`
(`if (!response.ok) return null`). Through it, **a 429 is indistinguishable from a 404.** Two
consequences:

1. `politeFetch`'s 403/429 hard-stop is exact only when given a transport that reports status. The
   tests do that. In production, on the default `safeFetchTransport`, a rate-limit wall arrives as a
   run of `fetch_failed` and is caught by the consecutive-failure rule instead — coarser, but it
   does stop the hammering.
2. The robots.txt fail-open/fail-closed decision could not follow RFC 9309's split (see below).

Widening `safeFetch`'s return to carry a non-2xx status would fix both and is a small, contained
change. I did not make it because LYS-415 requires that file preserved byte-for-byte. **Your call
whether that becomes a follow-up ticket.**

---

## §5 — Cooldown and ordering: the one translated mechanism

The spec's framing was slightly off on one detail, worth stating because it changed the design. In
the old engine (`enrichment.ts:377-389`) the two concerns rode on *different* columns:

- cooldown → `Business.lastEnrichedAt`
- ordering → `orderBy: { contactQualityScore: 'asc' }`

`contactQualityScore` is gone. **`Business.lastEnrichedAt` still exists**, and its schema comment
says outright: *"Drives the 7-day enrichment cooldown (AUDIT §3 do-not-lose)."* That shaped both
mappings.

**Semantics preserved verbatim (the contract):**
(a) a target enriched in the last 7 days is not re-enriched; (b) the least-enriched targets go first.

**(a) Cooldown → `EnrichmentAttempt.createdAt`, with `lastEnrichedAt` as a second source.**

`EnrichmentAttempt` is what the schema positions as the per-target attempt record, it already
carries both `businessId` and `eventId`, and it is the **only** signal that exists for Events at all
— `Event` has no `lastEnrichedAt` column and this ticket may not add one. So the primary mechanism
is "the latest attempt for this target is older than the cutoff", one query for the whole batch.

But I also kept `Business.lastEnrichedAt` both **written** (after every Business enrichment) and
**honoured** (either signal inside the window suppresses re-enrichment). Reason: a Business enriched
before this port shipped has a `lastEnrichedAt` and no attempt rows. Reading only attempts would
re-enrich every historical Business on the first run after deploy, spending Apollo/Hunter credits on
targets that were already done. Keeping the column truthful also honours its own schema comment and
protects any other reader of it.

**(b) Ordering → `coverageScore()` over live `ContactLink`s, ascending, sorted in JS.**

This one **cannot** be an `orderBy` at all. Coverage is now derived from two joined tables and is
not stored on the target, so there is no column to sort on. `selectTargets` loads the batch's links
in one query and sorts in memory.

`coverageScore` reuses `scoring.ts::calculateContactScore` rather than inventing a second notion of
"well covered": it projects the linked contacts onto the shape that function already expects (best
personal address → the old `ownerEmail` slot, second → the old `email` slot, generics → `genericEmail`).
A target with no live `ContactLink` scores 0 and therefore leads the batch — the same targets the old
query put first, for the same reason. Ties break on `id` so a batch is reproducible run to run.

**Cost, stated plainly:** the candidate set is materialised before ordering rather than ordered by
the database. Bounded by the org's target count and by `maxTargets` (default 500). That is the price
of ordering this schema cannot express in one statement.

---

## §2 — The robots.txt fail-open decision

**Decision: fail OPEN when robots.txt cannot be retrieved.** Recorded as the named constant
`robotsFailureMode` in `politeFetch.ts` so it is greppable and switchable.

RFC 9309 splits the failure cases: an *unavailable* robots.txt (4xx) means the crawler MAY access
anything (§2.3.1.3), while an *unreachable* one (5xx/network) SHOULD be treated as a complete
disallow (§2.3.1.4). That split is what I would have implemented.

`safeFetch` cannot express it — 404, 503, a TLS error and a timeout are all one `null`. So the two
cases are one case, and it had to be decided as a whole:

- Fail open: we crawl a few paths on a site whose robots.txt was briefly 503ing, and which would
  very likely have allowed us anyway.
- Fail closed: **every small-business site with no robots.txt at all** — the overwhelming majority
  of our targets, and a plain 404 — becomes un-enrichable. Coverage silently collapses and the
  pipeline looks broken rather than polite.

The asymmetry is not close. If `safeFetch` ever distinguishes statuses, split this into the two RFC
branches and make 5xx fail closed; that is the only reason the mode is a named constant.

Related: a missing robots.txt deliberately does **not** count toward the domain hard-stop budget
(`request(..., { countFailures: false })`). The consecutive-failure rule is about page requests
going nowhere, and a site with no robots.txt must not spend its budget on that 404.

---

## Other decisions and judgment calls

**Domain hard-stop has three triggers, not one.** Status-based (403/429, exact via the transport
seam); bot-challenge interstitial (works in production — a challenge is a 200 body); and
5-consecutive-content-less-responses with a **reset on success**. The third exists because the
scraper probes a fixed list of guessed paths (`/contact-us`, `/about-us`, `/team`) where 404s are
completely normal — a naive counter would abandon healthy sites. With the reset, a site where
`/contact` works is never stopped, and a site where nothing answers stops after 5 wasted requests
instead of 10.

**CAPTCHA detection is narrow on purpose.** An embedded `g-recaptcha` widget on a real contact page
is **not** a hard-stop. A large share of legitimate small-business contact forms embed reCAPTCHA, and
those are exactly the pages we most want to read; flagging them would gut coverage. Only whole-page
challenges/denials match, and only on bodies under 64 KB. There is an explicit negative test for the
reCAPTCHA-on-a-real-contact-page case.

**Ledger writes are additive-only, and that is stronger than the old "don't overwrite populated
fields" rule.** If a `Contact` already exists for `(organizationId, normalizedEmail)`, the writer
issues **no update at all** — not name, not role, not `source`, and an existing `ContactLink`'s
`priority` is untouched. New links append after the highest priority in use, so nothing can ever be
demoted. The consequence worth naming: **this writer never repairs a bad existing row.** A contact
whose name was scraped wrong stays wrong until a human or a deliberate correction path fixes it.
That is the intended trade — silently overwriting human-verified data is the worse failure.

**One ledger write per target, after the whole waterfall — not per provider.** Per-provider writes
would order the fallback chain by provider-completion instead of contact quality: an Apollo `info@`
would take priority 0 and a `jane.doe@` found by the later scrape would sit below it forever, since
nothing is ever demoted. Candidates from all providers are merged (same address found twice
collapses, the loser donating any field the winner lacks) and then ranked.

**A skipped provider writes no `EnrichmentAttempt`.** `ran: false` (no API key configured, or a gate
said no) is a configuration state, not an event worth a row per target per run. This matches the
legacy engine exactly — it only recorded an attempt once it had a result in hand. A provider that
*ran* and found nothing **does** get a row, with `resultData: { found: false }`.

**`Contact.source` vocabulary extended.** The schema comment lists `usssa | crawl | playeasy |
manual`. Providers map: apollo → `'apollo'`, hunter → `'hunter'`, website_scrape → `'crawl'`. I did
not collapse apollo/hunter into `'crawl'`: they are separately purchased data with different trust
and different cost, and collapsing them makes "where did this email come from" unanswerable at
exactly the moment someone asks why an Apollo credit was spent. **No schema change — the column is a
free-text `String?`.**

**Social links have nowhere to go in the ledger.** LYS-411 deleted `Business.instagramHandle` /
`facebookUrl` / `ownerLinkedin` / `twitterHandle`, and `Contact` never had them. The scraper still
extracts them and they are preserved in `EnrichmentAttempt.resultData.socialLinks`, and counted in
the run summary. **Nothing queryable holds them any more.** If drafting needs social handles for
personalisation, that needs a column and therefore a migration — out of scope here, flagging it.

**`website-scraper.ts`'s 45s cap now returns partial results instead of an empty one.** `doScrape`
mutates one shared `result` object so the timeout branch can return work already done. Previously a
scrape that found an email on page 1 and stalled on page 6 reported nothing at all. Per-domain
spacing makes hitting the cap materially more likely than it was, so discarding the work is no
longer an acceptable edge case. ~5 lines.

**`Event` has no `website`.** Its `sourceUrl` — the listing page it was discovered on — is the only
crawlable URL it carries, so that is what the scrape provider gets. Apollo still gets name +
address, which is the name+location path it already supports for website-less targets.

**`enrichSingleBusiness` takes `organizationId` from the Business row, not from the caller's auth
context.** The row's own org is the org whose ledger these contacts belong to, and the only route
that reaches it is operator-only (`requireSuperAdmin`), where reading across organizations is the
documented job. Tested explicitly. A tenant-facing caller must never be handed this function without
an org filter of its own — noted in the function's doc comment.

**Test seams added, production defaults unchanged.** `RunEnrichmentConfig` gained
`perTargetTimeoutMs` (default `PER_TARGET_TIMEOUT_MS` = 90s) and `delayBetweenTargetsMs` (default
500ms) so the poisoned-connection recovery is testable without a 90-second wait. `providers` and
`session` were already parameters. `PoliteSession` takes an injectable `transport` (default
`safeFetchTransport`) and `sleep`. The scraper's bypass guard test asserts structurally that
`website-scraper.ts` contains no `safeFetch` import, no bare `fetch(`, and no `axios` — behavioural
tests alone could not prove some *other* line doesn't call the network directly.

---

## Definition of done

- [x] Mixed batch (Businesses + Events) writes deduped Contacts + prioritized ContactLinks +
      EnrichmentAttempts, all org-scoped — `tests/lib/pipeline/enrichment.test.ts`. The fake Prisma
      applies `organizationId` filters **for real**, and several tests plant a foreign-org row so a
      dropped filter fails loudly.
- [x] A carried-in `usssa` director survives a crawl of the same target untouched — value, source
      and priority all unchanged. Four tests, including "no write of any kind was issued"
      (`fake.writes` is empty) and "survives three repeated crawls without drift".
- [x] A robots-disallowed path is never fetched — fixture-driven, asserted at both the session level
      and end-to-end through the real scraper.
- [x] A 429 on one domain halts that domain and the batch continues — asserted at the session level,
      through the scraper, and on the `runEnrichment` result. See the `safeFetch` blind-spot note
      above for the production caveat.
- [x] `tests/lib/safeFetch.test.ts` exists and passes — 73 tests.
- [x] `website-scraper.ts` cannot reach the network except through `politeFetch` — behavioural +
      structural guard.
- [x] `POST /api/admin/businesses/[businessId]/enrich` works end-to-end against the ledger — 11
      route tests.
- [x] tsc: **0** errors in touched files; total **425 < 453**.
- [x] `./gates.sh` passes at the repo root; 369 base tests + 253 new, none weakened or deleted.
- [x] This file.
- [x] Committed to the branch. Not merged, not pushed, not deployed.

## Out of scope, untouched (confirming)

No job worker, no cron wiring — `runEnrichment` / `selectTargets` / `enrichTarget` are exposed as
library functions for LYS-391 to consume. No `discovery.ts` or `google-places.ts` (LYS-391), no
Playeasy/USSSA adapters (LYS-392/400), no email-sending code (blocked on LYS-484), no
`admin-db.ts` beyond removing my own file's dead imports, no pages/UI, no middleware, no `supabase/`.
No schema change, no migration, and no Prisma command was run — so P4002 never came up.

---

## Draft message to share with the client

> The enrichment engine is rebuilt and back in service.
>
> Three things changed under the hood. First, contacts now live in a proper shared ledger instead of
> a handful of columns on each business — so a tournament director you reach through two different
> events is one person with one conversation history, not two. Second, each target now keeps a ranked
> list of who to contact rather than a single address, so if the primary bounces there's a documented
> fallback. Third, and most important for you: **a contact that came in from a partner feed is never
> overwritten by a later website crawl.** If a USSSA director's details are on file, a crawl can add
> the venue's general inbox underneath them, but it cannot replace them or push them out of first
> place.
>
> Enrichment also now runs on events, not just businesses — that was the main gap in the old system.
>
> Alongside that, all our website crawling now goes through one polite-crawling layer: we read and
> obey each site's robots.txt, we never make more than one request per second to the same domain, and
> if a site rate-limits or challenges us we stop contacting it for the rest of that run and record
> why. If a target's contact coverage comes back thin, the reason is now written down rather than
> guessed at.
>
> Two things worth flagging. Social media handles are still being collected but there's currently
> nowhere permanent to store them — they're preserved in the run records, but they're not yet
> searchable, and making them so needs a small database change. And the "run enrichment on one
> business" button in the admin area works again; it had been returning an error since the database
> migration.
>
> No data was migrated or deleted, and no schema changes were made.

*(Note for Zach: the last paragraph of that draft references the LYS-493 admin-button caveat. Trim
if the client never saw the error.)*

---

# Fix round — cross-vendor audit (fail/high, 4 findings)

All four confirmed real against source and fixed. Every fix has a regression test
that was **verified to fail against the pre-fix code and pass after** — I reverted each
fix in turn and confirmed the new tests go red, so none of them passes vacuously.

| Gate | Before fix round | After |
|---|---|---|
| `./gates.sh` | pass | **pass** (exit 0) |
| tsc total | 425 | **425** |
| tsc in touched files | 0 | **0** |
| vitest | 622 | **638** (+16) |

Baseline for the whole ticket remains 453 tsc errors / 369 tests on `origin/main` @ `980f37c`.

## 1. `selectTargets` paged before filtering and ordering — starvation

`business.findMany` and `event.findMany` both applied `take: maxTargets` with no
meaningful `ORDER BY`, *before* the cooldown filter and the coverage sort. Two
compounding failures, and the second one silently voided the §5 semantic this
ticket exists to preserve:

- **Starvation.** Postgres returns an arbitrary page. Recently-enriched rows can fill
  it, get stripped by the cooldown filter, leave the batch short — and a never-enriched
  target sitting past the page boundary is unreachable on *every* subsequent run, not
  merely deprioritised once.
- **Ordering was a lie.** "Lowest coverage first" only held *within* the arbitrary page.

Fixed: the candidate scan takes no `take`, and `maxTargets` is applied as the last step,
after cooldown and after the coverage sort. So what survives is the genuinely weakest
`maxTargets` across the whole org, and a dropped target is dropped only because it is
better covered than everything kept — it leads the next run. `log.info` fires with
`eligible`/`maxTargets`/`dropped` whenever truncation actually drops something; no
silent caps.

This is the same materialization trade §5 already accepted, now stated honestly: the
scan is the org's whole eligible set. I corrected the §5 doc comment, which still
claimed the scan was bounded by `maxTargets`, and added `CANDIDATE_SCAN_NOTE` recording
the real ceiling — if an org reaches six figures of targets, ordering must move into SQL
(a maintained `coverage_score` column or a view), **not** back to a pre-filter `take`.

Tests (5): a never-enriched target with an id sorting last is still selected first with
`maxTargets: 5` out of 30; the globally-weakest set is kept rather than a page's; exact
truncation; no truncation when the set fits; cooldown applied org-wide rather than
per-page. 3 of these fail pre-fix.

## 2. `contact-ledger.ts` check-then-create with no P2002 handling

`contact.findFirst` then `contact.create` with nothing between them. Two runs in one org
that both miss the same `normalizedEmail` — two workers enriching two targets sharing
`info@shared.test`, which is ordinary once LYS-391's worker lands — and the loser throws
P2002 on `(organizationId, normalizedEmail)` and aborts mid-target, losing the rest of
that target's chain. Same exposure on `contactLink.create` via
`(contactId, businessId)` / `(contactId, eventId)`.

Fixed:
- **Contact:** catch P2002, re-read the winner, adopt it and proceed to link. Additive-only
  semantics hold *exactly* — the winner's row is used as found and never updated, the same
  treatment any pre-existing contact gets. Counters stay honest: `contactsPreserved++`,
  not `contactsCreated++`.
- **ContactLink:** catch P2002 and treat as already-linked.
- A P2002 with nothing to re-read, or any non-P2002 error, is rethrown untouched —
  swallowing those would turn a real constraint bug into silent data loss.

`isUniqueViolation` duck-types on `code === 'P2002'` rather than
`instanceof Prisma.PrismaClientKnownRequestError`: the code is the stable contract, and
class identity breaks the moment two copies of `@prisma/client` end up in the tree.

**The test found a second-order bug in my own fix.** Treating a lost link race as "priority
not consumed" left the cached `maxPriority` stale — a rival occupied a slot we never read,
so the next candidate collided at priority 0 and "0 = primary" became ambiguous. Added
`readMaxPriority`, which re-reads the target's high-water mark on link-P2002 so the chain
stays contiguous and collision-free.

Tests (6): contact adoption preserving the rival's `name`/`source`/`verified` with zero
update writes; link treated as already-linked; the contiguous-priority case that caught
the second-order bug; unattributable P2002 rethrown; non-P2002 rethrown; and a guard on
the double itself (it enforces the real unique keys, and keeps NULL emails distinct as
Postgres does). 3 fail pre-fix.

## 3. `enrichTarget` timeout raced without cancellation — post-deadline writes

`withTimeout` is a `Promise.race`; it does not cancel the loser. A target that outran its
deadline kept executing and its continuation then wrote contacts, links, a **success**
attempt row and `lastEnrichedAt` — all after the batch loop had recorded that target as an
error and moved on. Concretely: returned counters wrong, a failed target carrying a success
attempt in the operator's own audit trail, and worst, `lastEnrichedAt` stamped so the
cooldown suppressed the retry for **seven days** on work that never landed.

Fixed as directed — gate the writes, no full cancellation (the providers hold HTTP and DB
handles this module does not own). A `TargetDeadline` flag is threaded into `enrichTarget`
and checked before the ledger write, before each attempt row, and before the
`lastEnrichedAt` update; it skips and logs.

> **Corrected in round 2 (C).** This section originally described the result as "all
> post-deadline writes are gated", which overclaims. The guarantee is **no write STARTS
> after the deadline**; a write already in flight when the deadline passes is not cancelled
> and can commit late. See round 2 (C) below for the residual and why it is acceptable. Also checked *before each provider call*, since
Apollo and Hunter charge per request and a target whose results will be discarded must not
keep buying more. `withTimeout` gained an `onTimeout` hook and now clears its timer on
settle, so a healthy target can never trip the flag late and a 90s timer no longer holds
the process open.

Tests (3): a provider that **resolves 80ms after a 20ms deadline** — asserting zero
contacts, zero links, only the waterfall failure attempt, and `lastEnrichedAt` still null;
no paid second provider invoked after the deadline; and a healthy target still writing
normally, so the gate isn't over-eager. 2 fail pre-fix. The original hang test used a
promise that never settles, which is exactly why this was invisible.

## 4. `politeFetch` `waitForTurn` reserved the slot after sleeping

The read-modify-write straddled the `await`: concurrent same-host callers all read the same
`earliest`, all slept to the same instant, and all fired together. Per-domain spacing
silently degraded to "one burst per interval" — under exactly the concurrency this layer
exists to make safe, and my own comment claimed callers queued rather than raced. It said
the opposite of what the code did.

Fixed: read `earliest`, compute `mySlot = max(now, earliest)`, publish
`mySlot + interval` **synchronously**, then sleep until `mySlot`. Nothing can interleave
between the read and the publish, so the Nth concurrent caller waits N intervals. Comment
rewritten to describe the actual mechanism and why the ordering is the whole guarantee.
This matters beyond LYS-415: `politeFetch` is the shared layer LYS-400's concurrent
scrapers will consume.

Tests (2): four fetches launched together, asserting the **transport's own timestamps** are
each ≥ 1 interval apart (timestamps are what the remote server experiences — sleep
bookkeeping can look right while requests still land together); plus a 6-deep burst
asserting queueing doesn't become dropping.

**Note on the test double.** These two tests use `vi.useFakeTimers()`, not the `fakeClock`
helper the sequential spacing tests use. `fakeClock` advances one shared counter per sleep,
which models sequential awaits only — three concurrent 1s sleeps would advance it 3s and
every request would appear to land at the same late instant. That artefact initially made
the new test fail against *correct* code; the trace showed slots were properly 1000ms
apart while the fake clock collapsed them. Virtual timers fire independently and model it
faithfully. The distinction is documented in the test.

## Still open, unchanged from the first round

Both flagged, neither fixed, both your call:

- **`safeFetch` collapses every non-2xx into `null`**, so a 429 is indistinguishable from a
  404 through it. `politeFetch`'s status-based hard-stop is therefore exact only via a
  status-reporting transport; in production the consecutive-failure rule is the backstop.
  Widening that return type is small and contained. `safeFetch.ts` is still byte-for-byte
  unchanged — `git diff origin/main..HEAD` does not list it.
- **Social handles have nowhere queryable to live.** Preserved in
  `EnrichmentAttempt.resultData` only. Making them queryable needs a column and a migration.

No schema change, no migration, no Prisma command run in this round either.

---

# Fix round 2 — second cross-vendor audit on the settled diff (4 findings)

Triaged as the audit directed: two code fixes, one wording correction, one comment. Both
code fixes have regression tests **verified to fail against the pre-fix code** — reverted
each in turn and confirmed red (4 tests for A, 3 for B).

| Gate | Round 1 | Round 2 |
|---|---|---|
| `./gates.sh` | pass | **pass** (exit 0) |
| tsc total | 425 | **425** |
| tsc in touched files | 0 | **0** |
| vitest | 638 | **650** (+12) |

## (A) `parseRobots` obeyed only the first matching user-agent group — CODE FIX

`groups.find(...)` took a single group. RFC 9309 §2.2.1 requires obeying every matching
record, and repeated user-agents are common in real files (two editors, or a plugin
appending its own block). So:

```
User-agent: *
Disallow: /private

User-agent: *
Disallow: /admin
```

left `/admin` freely fetchable. Silently crawling a path the site owner disallowed is the
exact failure this module exists to prevent — and it would have been invisible in
production.

Fixed: all groups matching our token are combined (rules concatenated, largest
`Crawl-delay` taken). Specificity still decides *which* set is combined — an explicit
record for our token wins outright over `*`, so combining does not let a `*` blanket ban
override a record that deliberately grants us access. That distinction has its own test,
because merging everything would be a different bug in the opposite direction.

Tests (5): the two-group fixture from the finding; repeated groups naming our own token;
specificity preserved against multiple `*` groups; largest crawl-delay across groups;
`Allow` rules merging correctly under longest-match. 4 fail pre-fix.

## (B) Robots checked only for the requested URL, not the redirect target — CODE FIX

`safeFetch` follows redirects internally and exposes no per-hop hook, so `a.test/contact`
(allowed) could 302 to `b.test/private` (disallowed) and the body came back `ok: true`.

Implemented the post-hoc mitigation as directed. After the transport returns,
`checkRedirectTarget` compares `result.finalUrl` against what we asked for; if it differs,
it loads the landed origin's robots and checks the landed path, and on a disallow returns
`{ ok: false, reason: 'robots_disallowed_redirect' }` with a `log.warn` instead of the
body. The new reason is surfaced in `describeSkips`, so it reaches
`EnrichmentAttempt.errorMessage` where an operator sees it.

**Stated plainly, in the code and here: the single fetch has already happened.** This does
not prevent the request. It prevents the disallowed body from reaching a caller, being
parsed, and becoming contacts. That is worth having on its own — nothing disallowed enters
the ledger — but it is a mitigation, not enforcement. Real per-hop enforcement means
teaching `safeFetch` to report or veto each hop, which this ticket forbids; it belongs with
the `safeFetch` follow-up alongside the 403/429 status gap.

One deliberate widening beyond the finding: the check fires whenever the final URL differs
from the requested one, not only cross-origin. A same-origin hop into a disallowed path is
the identical hole, and that origin's rules are already cached, so checking costs nothing.

Tests (7): cross-origin redirect into a disallowed path returns `ok: false` with no body
handed to callers; an allowed redirect target still returns its body; the same-origin case;
no extra work when there is no redirect; a withheld redirect does **not** count toward the
domain hard-stop (the domain did nothing wrong — we followed a link we shouldn't have); an
unparseable `finalUrl` is tolerated; and end-to-end through the real scraper, asserting the
leaked address appears in neither the contacts nor `resultData`. 3 fail pre-fix.

**Test-double correction this forced.** The `html()`/`plain()` helpers in
`politeFetch.test.ts` hardcoded `finalUrl: 'https://x/'`, which after this change would
fabricate a cross-origin redirect on every page fetch in the file. They now return
`finalUrl: ''` and `recorder` fills in the requested URL — matching `safeFetch`, which
reports a different `finalUrl` only when it actually followed a redirect.

## (C) "All post-deadline writes are gated" was too strong — WORDING ONLY

The audit is right and my round-1 wording overclaimed. Gating a flag cannot unsend a
statement: a write already **in flight** when the deadline passes is not cancelled and can
commit late.

The true guarantee is **no write STARTS after the deadline**. Corrected in the
`TargetDeadline` doc comment, in the `abandoned()` helper's comment, in the test name (now
"starts no write when a provider resolves after the deadline"), and in round 1's section
above by reference to this one.

Residual, now documented where the flag is defined: an in-flight attempt row or ledger
write may commit late. It is acceptable because the ledger writer is additive-only — a late
write can add a contact, link or attempt row but can never overwrite or demote anything, so
there is no corruption risk and no carried-in contact is at stake. Worst case is a
partially-written chain for a target the batch counted as failed; since a failed target's
cooldown comes from its attempt rows, it is re-enriched next run and the ledger converges.
The one write whose late commit would genuinely hurt — `lastEnrichedAt`, which would
suppress the retry for seven days — is last in the sequence and behind the same gate.

No code change.

## (D) Duplicate `ContactLink.priority` under concurrent same-target runs — COMMENT ONLY

Confirmed benign, and now commented at the `maxPriority` computation so the next reader
does not "fix" it into a transaction. Two reasons it does not matter:

- `ContactLink` has no unique on (target, priority) **by design**, and the schema states
  the tie-break: *"Fallback-chain ordinal, 0 = primary. Ties break by createdAt."* Every
  reader orders by `[priority asc, createdAt asc]`, so a duplicated ordinal still yields
  one deterministic chain.
- `PipelineJob` is unique on `(organizationId, idempotencyKey)`, so concurrent jobs against
  the same target are already prevented at the data layer.

A transaction here would serialize ledger writes across the whole batch to buy a tie-break
the schema already specifies. The comment says exactly that, and notes that the one case
that *did* matter — a concurrent link write leaving `maxPriority` stale and colliding at
priority 0 — is already handled by `readMaxPriority` on P2002.

No code change.

## Follow-up items, consolidated

Both still open, both your call, and (B) has now added to the first:

1. **`safeFetch` needs two things it currently cannot do**, and both are the same small
   change to its return/hook surface: report a non-2xx status (so `politeFetch`'s 403/429
   hard-stop is exact rather than relying on the consecutive-failure backstop), and expose
   or veto each redirect hop (so robots is *enforced* on redirects rather than mitigated
   after the fact). `safeFetch.ts` remains byte-for-byte untouched on this branch —
   `git diff origin/main..HEAD` does not list it.
2. **Social handles have nowhere queryable to live.** Preserved in
   `EnrichmentAttempt.resultData` only; making them queryable needs a column and a migration.

No schema change, no migration, no Prisma command run in this round either.
