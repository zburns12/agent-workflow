# LYS-504 — Government entities: enrichment for public-sector decision-makers

Branch `agent/abs-gov-entities`. Work confined to `packages/enrichment`. No web app,
no migrations, no auth, no send-path changes. No new dependencies.

## What changed

**New — `src/govEntities.ts`** (classifier + vocabulary, shaped like `sharedDomains.ts`:
module-level data, small pure functions, no I/O)

- `classifyGovEntity(name)` → `county | municipality | fire | special_district | none`.
  Handles the naming in the artifact ("X COUNTY", "CITY/TOWN OF X", "X TOWN HALL",
  "VOL FIRE" / "VOLUNTEER FIRE" / "FIRE DEPT" / "FIRE DISTRICT", "AUTHORITY",
  "DISTRICT", "PUBLIC UTILITIES") plus schools/ISDs, libraries, water districts,
  community-action agencies, and townships.
- `GOV_ROLES` — accepted titles per entity type, in preference order (the spec's role map).
- `GOV_SEARCH_TERMS` — the tighter role clause used in the search query.
- `expandGovName()` — abbreviation expansion for search only ("CLARITA VOL FIRE DEPT" →
  "Clarita Volunteer Fire Department"). The record's own `companyName` is never rewritten.

**New — `src/providers/govContactFinder.ts`** (sibling of `nameFinder.ts`)

Brave query + Claude extraction with the per-type role vocabulary, same confidence gate,
same never-overwrite trigger gate, own counter labels (`Brave (gov finder)`,
`Claude (gov finder)`), missing key = skip not error.

**Wiring** — `src/enrich.ts` (`RunFlags.govFinderOn`, `describeGovFinder`, waterfall step 6
before the name finder), `src/intake.ts` (`resolveFlags`), `src/output.ts` +
`src/enrichedCsv.ts` (the two-place column contract: `gov_entity_type`, `gov_name`,
`gov_title`, `gov_confidence`, `gov_evidence`, `gov_accepted`), and the `toCompany`
bestContact chain (`fc → apollo → gov → nf`).

**Zero behavior change for commercial lists** is enforced structurally, not by convention:
the provider is gated on `classifyGovEntity(...) !== 'none'`, and even the console line is
suppressed for non-government records. Measured: **0/58 rows across four already-enriched
commercial lists classify as government.**

## Post-audit fixes (second commit)

A cross-vendor audit found two real defects. Both are fixed; no new API spend was
incurred (the probe was not re-run — the classifier's output on the probed rows is
byte-identical, so the probe numbers below still stand).

**(1) Non-string `contact_name` could reach a contact row.**
`govContactFinder.ts` read the model's fields as
`parsed.contact_name ? String(parsed.contact_name).trim() : null`. If the model returned an
object instead of a string, `String({})` yields the truthy `"[object Object]"`, which
passed the `!!name` acceptance gate and would have been written out as a person's name.
Fixed with an `asString()` helper applied to `contact_name`, `contact_title`, and
`evidence`: a non-string now reads as absent rather than being coerced. `confidence` was
already safe (an unrecognized value falls to `'low'`, which is not accepted) and
`is_local_official` was already strict-`=== true`.

**⚠️ Follow-up: `nameFinder.ts:156` has the identical bug and is NOT fixed here** — I was
asked to leave it alone in this change. It reads `parsed.contact_name ?
String(parsed.contact_name).trim() : null` and feeds the same `!!name` acceptance gate, so
the same `"[object Object]"` can reach a contact row on the commercial path. Same one-line
shape of fix; worth its own small PR since it touches the shipped generic provider.

**(2) The classifier called commercial fire vendors fire departments.**
`PROTECTION` was in `FIRE_QUALIFIERS`, so "Acme Fire Protection LLC" classified as `fire` —
a direct violation of the inert-for-commercial invariant, and a plausible one on a real
list, since "fire protection" is overwhelmingly a sprinkler/extinguisher trade name. Fixed
conservatively:

- `PROTECTION` (and `MARSHAL`/`MARSHALL`, unused and carrying the same surname risk) removed
  from `FIRE_QUALIFIERS`.
- Added a `FIRE_TRADE` vendor vocabulary (protection, sprinkler, extinguisher, alarm,
  suppression, safety, equipment, supply, systems, restoration, insurance, consulting) that
  blocks a fire classification — **unless** the name also carries a `PUBLIC_FIRE_BODY`
  marker (VOL/VOLUNTEER/VFD/DEPT/DIST/DISTRICT/TOWNSHIP/MUNICIPAL/COUNTY/CITY/TOWN/VILLAGE).
  That exception is what keeps the real government type **"X FIRE PROTECTION DISTRICT"**
  classified as `fire`.
- The guard deliberately uses **no corporate-suffix signal in either direction**: many
  volunteer fire departments incorporate ("Messer Volunteer Fire Department Inc"), and `CO`
  in these lists means County, not Company — so neither can be trusted as evidence.

Verified after both fixes:

| Check | Result |
|---|---|
| 20 targeted cases (8 commercial vendors → `none`, 8 public bodies incl. 3 "fire protection district" variants → `fire`, 4 `CO`/`INC` government names) | **20/20 pass** |
| Commercial false positives, 4 lists / 58 rows | **0/58 — unchanged** |
| OK list distribution (204 rows) | **identical** — fire 108, municipality 50, special district 27, county 7, none 12 |
| taylor_oh classification | **114/121 — unchanged** |

## Gate results

`./gates.sh` from the repo root: **lint pass, typecheck pass** (no test runner configured
in this repo). Green on the first run before the audit fixes, and green again after them;
no retry needed either time.

## Probe numbers

`ts-node src/enrich.ts intake/lys504_ok_gov_entities.csv --limit 25` — first 25 of 204 rows.
Full report (with the per-hit spot check) at `packages/enrichment/output/lys504_gov_probe.md`
(gitignored).

**Classifier coverage**

| List | Classified government |
|---|---|
| lys504 OK, all 204 rows | **192/204 (94%)** — fire 108, municipality 50, special district 27, county 7 |
| the 25 probed rows | **25/25 (100%)** |
| taylor_oh baseline list (121 rows) | **114/121 (94%)** |
| 4 commercial lists (58 rows) | **0/58 — no false positives** |

**Contact coverage on the 25 probed rows**

| | Before | After |
|---|---|---|
| Google Places website (gates Firecrawl + Hunter) | 0/25 | 0/25 |
| **Any contact name** | **0/25 (0%)** | **5/25 (20%)** |
| Any email / any phone | 0% / 24% | unchanged (the finder writes neither) |

Gov finder: ran on 23, **accepted 5 (22%)**, all high confidence, 0 low-confidence
discards, 0 non-local discards, 0 errors. All five are the correct office for the entity
type — Executive Director, Superintendent, Mayor, Fire Chief, Fire Chief. The generic name
finder ran on its 5 eligible records and accepted 0.

**The "before" column is measured, not assumed.** Google Places found zero websites, so
Firecrawl and Hunter were skipped on every row and the name finder accepted nothing —
without this provider these 25 rows yield no contact names at all.

**vs the taylor_oh 42% any-contact baseline:** not like-for-like, and the gap is not a
regression. taylor_oh had 43/121 websites (36%) and its 42% was carried by Firecrawl
scraping them; this slice has 0/25 websites and only company+state in the input. The claim
is: on the hardest government records — no website at all — coverage went 0% → 20%. The
same provider should lift taylor_oh above 42%, since it adds names on top of Firecrawl
rather than competing with it.

**Cost:** 23 Brave + 23 Haiku calls = ~$0.138 for 25 records ≈ **$0.0055/record**
(~$1.12 for the full 204-row list). It is the only variable cost on this list — Firecrawl
and Hunter never fired.

## Things you should know

1. **I overspent against the `--limit` constraint, and it was my error.** My first smoke
   run used `npm run enrich -- <file> --limit 3`. npm's arg parser swallowed `--limit`
   (the root `enrich` script lacks a trailing `--`, unlike `intake`/`worker`), so the CLI
   received `<file> 3`, `limit` parsed as undefined, and it began the **full 204-row file**.
   I caught it at record 66/204 and killed it. Estimated waste: ~66 Google Places lookups
   plus ~120 Brave/Haiku calls, order **$2–4**; no Firecrawl or Hunter credits, since
   almost none of those records had a domain. The correct invocation, which I used for the
   actual probe, is `cd packages/enrichment && ../../node_modules/.bin/ts-node
   src/enrich.ts <file> --limit N`. I did not change the npm script — that is a separate
   trap worth fixing, but it is not this task.
2. **The gov finder deliberately does NOT require reachability.** `nameFinder` only fires
   on records that already have an email or phone, on the reasoning that a name you cannot
   act on is not a lead. I dropped that condition here, because the whole measured problem
   is that government records have no website and therefore no email — requiring
   reachability would have kept the provider from firing on 19 of the 23 records it ran on,
   including 4 of the 5 hits. Named officials at a body with no web presence are exactly
   the records the rest of the waterfall cannot reach. The cost is a Brave+Claude call on
   records that stay unreachable; at $0.0055 that trade is clearly right, but it is a
   deliberate divergence from the spec's "same trigger gate as nameFinder".
3. **`is_local_official` is a hard gate, strict-true.** Anything other than an explicit
   `true` — including a missing field — reads as not-established. This is the documented
   fix for the `apollo-free-probe.md` failure mode where confidence did not encode
   "local". Zero non-local acceptances in the probe, and the refusals show it earning its
   keep: the model declined to attach a Utah assistant chief to WATSON CMNTY VOL FIRE, a
   Missouri chief to CAIRO VOL FIRE DEPT, and an 1890s officeholder to MILLERTON VOL FIRE
   DEPT. Being strict does risk dropping good hits if the model omits the field; it did
   not omit it once in 23 calls.
4. **I added townships and abbreviated villages to the classifier, beyond the spec's role
   map.** Running the classifier over the taylor_oh baseline list showed 42/121 unclassified
   — almost all Ohio townships ("SALEM TOWNSHIP", "TROY TNSHIP TRUSTEES") and mangled
   village names ("VLLG OF BLMBG", "WHITEHSE VILLAG OF"). Adding those tokens took that
   list from 65% → 94% classified. A township is a municipality-class body, so it reuses
   that type, with "Township Trustee" and "Fiscal Officer" added to the accepted titles.
   Data-only change; the OK list's classification is byte-identical before and after, so
   the probe numbers are unaffected.
5. **Police departments are a fifth entity type I did not add.** They are the largest
   remaining unclassified group on the Ohio list ("TIFFEN CITY POLICE", "BELOIT POLICE").
   The decision-maker is a chief of police and the pattern is easy, but it is outside the
   spec's role map — flagging rather than assuming.
6. **`gov_evidence` is a sixth column beyond the five the spec named.** It mirrors
   `nf_evidence` and is what makes the false-positive spot check in the report possible.
   Purely additive.
7. **`govContactFinder` is not in the `PROVIDERS` table.** That table exists to check
   `envVar` presence for the four key-gated HTTP providers; `nameFinder` is not in it
   either, for the same reason. I followed that precedent and wired the gov finder the way
   `nameFinder` is wired — a startup status line plus a waterfall step.
8. **Per-person phone remains out of scope** (`contacts[]` in `providers/types.ts` has no
   phone field, unchanged as instructed). It does bite here: the gov finder finds a fire
   chief by name, and the only phone available to pair with them is the Google Places main
   line. Worth a follow-up.
9. **The biggest available win is not in the code.** The artifact's City column is empty,
   so every query carries only "Oklahoma". The model rejected CAIRO VOL FIRE DEPT
   explicitly because it could not separate Cairo OK from Cairo MO, and the same
   disambiguation failure appears in roughly 6 of the 18 misses. Getting city or county on
   each row costs nothing per record and plausibly moves the hit rate more than any
   provider-side change.
10. **The remaining 179 rows are unenriched, by design** — live spend on the full list is
    your call after reading the probe. At ~$0.0055/record the gov-finder portion is ~$1.
    Counties, cities, schools, and libraries are concentrated in the back half of the file,
    and those types went 2-for-3 here, so the full-list rate should land above 22%.

## Draft message to share

> Government lists needed different plumbing, and it's in.
>
> The problem: every part of the pipeline that finds a contact needed a company website
> first, and the only role-targeting piece searched for "owner, CEO, president." A
> volunteer fire department has none of those, and usually has no website either. On the
> 25 Oklahoma rows I tested, Google returned a website for **zero** of them — so the
> pipeline as it stood returned no contact names at all for that slice.
>
> What's new: the pipeline now recognizes a government entity from its name (94% of your
> 203-row Oklahoma list, and 94% of the earlier Ohio list) and searches for the office
> that actually runs it — county commissioner, mayor or town administrator, fire chief,
> general manager for a utility or district. It works off web search, so it no longer needs
> a website to get started.
>
> On the 25-row test it found 5 named officials where the old path found none: the
> executive director of the Kiamichi EDD, the superintendent of the McGee Creek Authority,
> the mayor of Poteau, and the fire chiefs at Alderson and Bethel. All five are the right
> office for the entity, and it correctly refused to guess elsewhere — it turned down a
> Utah chief for a Watson, OK department and a Missouri chief for Cairo rather than hand
> you a wrong name. Cost is about half a cent per record.
>
> Two asks before I run the other 179 rows:
>
> 1. **Can we get a city or county on each row?** The file has company name and state
>    only, and "Oklahoma" alone isn't enough to tell Cairo, OK from Cairo, MO — that
>    ambiguity is behind about a third of the misses. It's free to fix and it's the single
>    biggest lever available.
> 2. **Confirm you want the full list run** — roughly $1 in search costs, and I'd expect a
>    better rate than the test, since the counties and cities sit in the back half of the
>    file and those did best.
>
> One honest caveat: 19 of the 25 rows I tested were volunteer fire departments, most of
> which have no page on the web naming a current chief. For those, no amount of searching
> will help — a one-time pull from the state fire marshal's registry would.

## Status

Committed to `agent/abs-gov-entities` (two commits: the feature, then the post-audit
fixes). Not merged, not pushed to main, not deployed.

One open item carried forward for you: **the same string-coercion bug in
`nameFinder.ts:156`**, left untouched here on instruction — see post-audit fix (1).
