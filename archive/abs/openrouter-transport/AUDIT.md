# Cross-vendor audit findings — LYS-461 (Tier A, blocks merge)

Independent GPT-5.5 audit of commit `02485f4`, verdict **do-not-merge**. The two
criticals below were then re-verified by the orchestrator directly against your
code. Both are real. Fix these, then re-run gates + tests.

Good news first, so you don't re-litigate it: the auditor **confirmed** your §5
doc findings. `provider` genuinely is accepted on `/api/v1/messages` (it's a named
property of `MessagesRequest` in OpenRouter's published OpenAPI spec),
`X-OpenRouter-Metadata` is a real documented header whose response shape matches
what `transport.ts` reads field-for-field, and both model slugs are live and
correct. Your assumption 6 was right. Don't change any of that.

---

## CRITICAL 1 — a 402 hard-fails every LLM call in the monorepo

`classify.ts:97` — `classifyHttpFailure` **defaults unrecognised statuses to
`permanent`**, which means no breaker trip AND no fallback (`transport.ts:163`
throws).

`payment_required` (HTTP 402, "the account or API key has insufficient credits")
appears in none of your three error-type sets, so it falls through the status
ladder: not 408/429/>=500, not 401/403 → `permanent` → throw.

**Failure:** OpenRouter credit balance hits zero. Anthropic is 100% healthy with a
valid key sitting right there. Every LLM call in the app dies anyway. The breaker
never opens because a `permanent` failure doesn't trip it. Enrichment lists go
entirely to `failed_contacts`; Nick's generation modal throws. A billing event
becomes a total AI outage.

Same path for `token_limit_exceeded` (HTTP 400, an OpenRouter-side credit cap that
cannot occur on the direct leg) and possibly for 404-no-providers (see below).

**Your own SUMMARY §6.A.5 names this exact scenario** — "a gateway that 402s
during launch week is an outage the breaker will treat as permanent, not
transient" — and then ships it unaddressed.

**Fix — invert the default.** `permanent` should require a *recognised*
provider-independent error type; everything unrecognised should fall back. Keep
`permanent` for exactly: `context_length_exceeded`, `content_policy_violation`,
`invalid_request`, `max_tokens_exceeded`, and a genuine unknown-model 404. Add
`payment_required` to the no-trip-but-DO-fall-back bucket alongside auth (an
out-of-credit gateway is not a sick pipe, but the direct path will absolutely
succeed where it failed).

This one change also fixes `token_limit_exceeded` and the 404 case below.

## CRITICAL 2 — the breaker latches permanently in half-open

`breaker.ts:62` + `transport.ts:150`.

`allowsRequest()` sets `probeInFlight = true` on the open→half-open transition
(:57). `probeInFlight` is cleared **only** in `recordSuccess()` (:72) and `open()`
(:90). `transport.ts:150` calls `recordFailure()` only `if (shouldTrip(failure))`.

So when a half-open probe returns any **non-transient** failure — 401 from a
rotated key, 402, a content-filter 400, a 404 — neither method is called.
`probeInFlight` stays `true` forever. And the half-open branch of
`allowsRequest()` has **no time-based escape** (the elapsed/cooldown check exists
only in the `open` branch), so nothing can ever reopen the gate.

**Failure:** the gateway is silently never attempted again for the rest of the
process lifetime. No log, no error, gates green, `snapshot()` reports a
plausible-looking `half-open`. The app quietly reverts to direct-Anthropic-only —
deleting exactly the redundancy this project exists to buy — until the Railway
worker or Vercel lambda restarts. The auditor transliterated your breaker into
plain JS and ran it: a full simulated day later, with a healthy gateway, it still
reports `gateway-skipped`.

Your existing `testBreakerTripsOn503` misses this because a 503 probe *is*
transient, so it routes through `recordFailure()` → `open()`, which happens to
clear the latch. The one covered case is the one that works.

**Fix, both halves:**
1. `transport.ts` — always release the probe. In the `else` branch of
   `if (shouldTrip(failure))`, call a new `breaker.recordProbeAbandoned()` that
   sets `probeInFlight = false` and, if state is `half-open`, calls `open()`.
2. `breaker.ts` — make half-open self-healing regardless. In the half-open branch
   of `allowsRequest()`, if `probeInFlight && now() - (openedAt ?? 0) >=
   cooldownMs * 2`, clear the latch and allow a fresh probe.

**Add tests** that fail the half-open probe with a 401 and with a 400, and assert
the gateway is attempted again after the cooldown. A repro is at
`/private/tmp/claude-501/-Users-zachburns-code-agent-workflow-orchestrator/0b0fb36b-f1ea-4b4f-9655-ef86cc274b78/scratchpad/breakerRepro.js`
if useful.

---

## HIGH — 404 "no allowed providers available"

OpenRouter's docs are internally inconsistent on what fires when the key-level
allowlist yields zero eligible endpoints: the router-metadata page documents a
**404** ("No allowed providers are available for the selected model"), the errors
page says **503**. Your code is correct for 503 and hard-fails on 404.

This is precisely the multi-provider-outage case the project exists to survive,
and it gets more likely once ZDR drops Azure. Covered by the CRITICAL 1 fix if you
invert the default; do not special-case it separately.

## MEDIUM — the gateway timeout doesn't cover the body read

`transport.ts:227-233`. `clearTimeout(timer)` is in a `finally` that closes at
:229, before `res.text()` (:231) and `res.json()` (:233). `fetch` resolves on
headers, so a stalled body falls back to undici's `bodyTimeout` (300s default),
not your configured 60s — 5x the value an operator thinks they set. Hoist the
`try` to enclose the body reads so the AbortController still governs the stream.

## MEDIUM — a 403 guardrail block tells the operator to rotate a good key

`classify.ts:93` maps 403 unconditionally to `auth`, but OpenRouter documents 403
as covering guardrail and moderation blocks too (`permission_denied`). A blocked
page then emits "OpenRouter rejected the credential — check OPENROUTER_API_KEY",
sending Zach to rotate a perfectly good key during launch week, and re-sends the
same blocked content to Anthropic at full cost. Gate the warning on
`status === 401 || errorType === 'authentication'`.

## MEDIUM — verify the smoke test compiles (it is in no gate)

`packages/enrichment/tsconfig.json` has `include: ["src/**/*.ts"]`, so
`tools/openrouterSmokeTest.ts` is typechecked by nothing. Its first run is Monday,
against a live billable key. Verify for free, with no spend:

```
npx ts-node --typeCheck packages/enrichment/tools/openrouterSmokeTest.ts
```

with `OPENROUTER_API_KEY` unset — it should hit your fail-fast branch and exit 1
without a compile error. Report the result.

## Doc corrections in SUMMARY.md (no code)

- **Overstated web-side breaker coverage.** The breaker is process-wide module
  state. That works for the long-lived Railway worker, but `apps/web` spreads
  calls across lambda instances that each start `closed` at zero and get recycled,
  so web rarely accumulates 3 consecutive failures and mostly won't trip. Say so
  plainly in §2 and in the client message rather than implying uniform protection.
- **`skipReason: 'no ANTHROPIC_API_KEY'`** at `rebrandDetector.ts:62` and
  `nameFinder.ts:121` is now wrong under an OpenRouter-only deployment, and unlike
  the `enrich.ts:428` log line you already flagged, this string lands in the
  client-visible enrichment CSV. Change both to `'no LLM credential'`.
- `config.ts:88` silently coerces an unrecognised `OPENROUTER_SORT` to `latency`;
  `exacto` is a real value in OpenRouter's `ProviderSort` enum. Accept it, and
  warn once on an unrecognised value instead of silently defaulting.

## Optional, defence in depth

`rebrandDetector.ts:89` and `nameFinder.ts:144` call `callClaude` with no
try/catch, unlike the other three enrichment call sites. Largely mooted by the
CRITICAL 1 fix, but wrapping them in the same shape the siblings use is cheap.

---

## When done

Re-run `./gates.sh` from the repo root and `npm test -w @abs/enrichment`, append a
"Post-audit fixes" section to `.agent/SUMMARY.md` covering what changed and the
new test coverage, and commit. Same hard stop: branch only, no merge, no push, no
deploy.
