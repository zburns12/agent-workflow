# SUMMARY — ABS / openrouter-transport (LYS-461 Phase 1)

Branch: `agent/abs-openrouter-transport` (cut from `main`). **Committed, not merged,
not pushed to main, nothing deployed, no Railway/Vercel env touched.**

---

## 1. Inventory (Definition of Done item 1)

### LLM call sites

Every LLM call in the monorepo funnels through one of two hand-rolled `fetch`
wrappers, exactly as the spec's assumption #1/#2 predicted. Full grep for
`callClaude|hasAnthropicKey|parseJsonLoose|HAIKU|SONNET|api.anthropic.com`:

| Origin | File | Uses |
|---|---|---|
| enrichment | `src/providers/aiExtractor.ts:60` | `callClaude` (default HAIKU) + `hasAnthropicKey` gate at :53 |
| enrichment | `src/providers/rebrandDetector.ts:89` | `callClaude` (default HAIKU) + gates at :26, :62 |
| enrichment | `src/providers/nameFinder.ts:144` | `callClaude` (default HAIKU) + gates at :47, :121 |
| enrichment | `src/llmNormalizer.ts:131,144` | `callClaude` via injectable `ClaudeCall`, explicit `model: HAIKU` |
| enrichment | `src/enrich.ts:23,427` | `hasAnthropicKey()` gate + warning only |
| enrichment | `src/providers/firecrawl.ts:11,192,234` | **`hasAnthropicKey()` gate only** — *not listed in the spec*, see below |
| web | `lib/generate.ts:54,116` | `callClaude` (default SONNET) |
| web | `lib/selection.ts:145,191` | `callClaude` with `model: HAIKU` + `hasAnthropicKey()` gate |

**One call site beyond the spec's list:** `packages/enrichment/src/providers/firecrawl.ts`
imports `hasAnthropicKey()` to decide between AI extraction and regex fallback.
It does not call `callClaude` directly, so it is covered by the unchanged
`hasAnthropicKey` export — no edit needed.

No caller in enrichment passes an explicit `model`; they all take the `HAIKU`
default. Web uses `SONNET` (generate) and `HAIKU` (selection). All three are in
the mapping table, so nothing in the repo can hit the unmapped-model throw today.

### Env var locations

| Location | Status |
|---|---|
| `packages/enrichment/.env.example` | **updated** — `OPENROUTER_API_KEY` + `ANTHROPIC_API_KEY` + optional tuning vars |
| `apps/web/.env.example` | **updated** — same |
| Railway (enrichment worker service) | **Zach, manual** — see §5. `railway.json` runs `npm run worker` → `ts-node src/intake.ts` from source, so no build change is needed |
| Vercel (`@abs/web` project) | **Zach, manual** — see §5 |
| CI | **none exists.** No `.github/workflows`, no CI yaml anywhere in the repo |

---

## 2. What changed, by file

### New — `packages/shared/src/llm/` (the one transport module, 601 lines)

Placed at the spec's *preferred* location. It is **not** re-exported from
`packages/shared/src/index.ts`, keeping that barrel client-safe. Carries no
`@abs/*`, Supabase or Next.js imports, so it lifts into a standalone package
later without untangling.

- **`models.ts`** — explicit bidirectional model-id table.
  `claude-haiku-4-5-20251001 ⇄ anthropic/claude-haiku-4.5`,
  `claude-sonnet-4-6 ⇄ anthropic/claude-sonnet-4.6`. Both slugs verified live
  against `https://openrouter.ai/api/v1/models` on 2026-07-30. No string
  munging; `UnmappedModelError` on any id missing from the table, in either
  direction.
- **`breaker.ts`** — `CircuitBreaker` with closed → open → half-open → closed.
  Injectable clock so tests drive cooldowns without sleeping. Single-probe latch
  so a half-open state cannot fan out concurrent probes, plus
  `recordProbeAbandoned()` and a 2x-cooldown self-heal so that latch can never
  pin the gateway off permanently (see Post-audit fix C2).
- **`classify.ts`** — failure classification, split into two *independent*
  decisions (this distinction is the core of the design, see §4 assumption 2).
  Five kinds; the default is **fall back**, and only a recognised
  provider-independent failure refuses the direct path:

  | kind | trips breaker | falls back | covers |
  |---|---|---|---|
  | `transient` | **yes** | yes | connection errors, timeouts, aborts, 5xx, 429, 408, `provider_overloaded`/`provider_unavailable`/`timeout`/`server`/`rate_limit_exceeded` |
  | `auth` | no | yes | 401/403, `authentication` |
  | `billing` | no | yes | 402, `payment_required`, `token_limit_exceeded` |
  | `permanent` | no | **no** | `context_length_exceeded`, `content_policy_violation`, `invalid_request`, `max_tokens_exceeded` |
  | `unknown` | no | yes | everything else, incl. 404-no-allowed-providers |

  `isCredentialFailure()` narrows the "rotate your key" warning to
  `status === 401 || errorType === 'authentication'`, so a 403 guardrail block
  does not send an operator after a working key.
- **`config.ts`** — env config, all values with working defaults, read lazily
  per call (matching the existing `ai.ts` style).
- **`transport.ts`** — `callMessages()`. Gateway leg → direct leg. Model
  validated *before any I/O*.

  **Breaker coverage is not uniform across the two apps — read this before
  relying on it.** The breaker is process-wide module state. That is exactly
  right for the **Railway enrichment worker**, which is a single long-lived
  process: consecutive failures accumulate and the breaker genuinely trips,
  cools down and probes. It is much weaker in **`apps/web`**, where calls are
  spread across Vercel lambda instances that each start `closed` at zero and get
  recycled — an instance will usually not see 3 consecutive gateway failures
  before it dies, so web will mostly *not* trip. What web still gets on every
  single call, independent of breaker state, is the per-request fallback: any
  transient/auth/billing/unknown gateway failure is retried on the direct
  Anthropic path immediately. That per-call fallback — not the breaker — is what
  actually protects the generation modal. The breaker's job on the web side is
  only to avoid a wasted gateway round-trip during a sustained outage, and it
  will do that unevenly. Cross-instance breaker state would need shared storage
  and is out of scope for Phase 1.
- **`index.ts`** — public surface.

### Rewritten as thin adapters (behaviour-preserving)

- **`packages/enrichment/src/ai.ts`** — `callClaude` still returns
  `string | null`, still returns `null` when no key, still increments
  `opts.counter` with `counterLabel || 'Claude'` before the call. `HAIKU`,
  `hasAnthropicKey`, `parseJsonLoose` exports unchanged. 49 → 37 lines of logic.
- **`apps/web/lib/ai.ts`** — `callClaude` still returns `string`, still throws
  when no key, still defaults to `SONNET`/1200 tokens. `SONNET`, `HAIKU`,
  `hasAnthropicKey`, generic `parseJsonLoose<T>` exports unchanged.

`parseJsonLoose` is deliberately left duplicated in both files: the two versions
have different signatures (`string | null` vs generic over `string`) and it is
not transport. Deduping it would widen the diff past "same requests, different pipe."

### Config

- **`apps/web/tsconfig.json`** — one added `paths` entry:
  `"@abs/shared/src/llm": ["../../packages/shared/src/llm/index.ts"]`.
- **`packages/enrichment/tsconfig.json`** — **reverted to unchanged.** See the
  rootDir finding in §4 assumption 1.
- **`packages/enrichment/package.json`** — `test` now runs both probes;
  new `smoke:openrouter` script.
- Both `.env.example` files — documented in the existing comment style.

### New tests / tools

- **`packages/enrichment/src/llmTransport.test.ts`** (554 lines, 104 assertions) —
  plain ts-node script in the `llmNormalizer.test.ts` idiom (`check(name, cond, detail)`,
  injected fake transport, no network, exit 0/1). Covers everything the spec
  asked for plus the half-open probe cycle, the kill switch, gateway-only
  operation, per-status trip/fallback policy, and the round-2 regression cases
  listed in §9.
- **`packages/enrichment/tools/openrouterSmokeTest.ts`** — one real request per
  allowlisted provider, prints serving provider / resolved model / latency /
  token counts. Fails fast with a clear message when `OPENROUTER_API_KEY` is
  absent. Pins each request with `only: [provider]` + `allow_fallbacks: false`
  and a fresh threshold-1 breaker per provider, so one dead provider cannot mask
  the ones probed after it. Never reads an input file.

---

## 3. Gate results

| Check | Result |
|---|---|
| `./gates.sh` (repo root) | **PASS** — lint: pass, typecheck: pass. First run, no retry needed. |
| `npm test -w @abs/enrichment` | **PASS**, exit 0 — 94 assertions across both probes (`llmNormalizer.test.ts` + `llmTransport.test.ts`), zero failures. |

Two extra checks run beyond the required gates, because `gates.sh` only runs
`tsc --noEmit` and would not have caught a module-resolution break in either
runtime:

| Extra check | Result |
|---|---|
| `npx next build` (apps/web) | **PASS**, exit 0 — confirms webpack resolves `@abs/shared/src/llm` through the workspace symlink, not just tsc |
| `npm run build -w @abs/enrichment` (tsc emit) | **PASS**, exit 0 — confirms the new cross-package import does not break the emit build under `rootDir: "src"` |

The live three-provider smoke run is **not** included: no `OPENROUTER_API_KEY`
exists anywhere in the repo or env yet (spec assumption #6). That run is Zach's
step — §5.

---

## 4. Assumptions made beyond the spec

**1. Module placement worked, but the `paths` entry was the trap — not the
import.** The spec warned that importing shared `.ts` source from enrichment can
fail the enrichment tsc gate with TS6059. It does — *but only if you add a
tsconfig `paths` entry for it.* An explicit `paths` mapping makes TypeScript
treat the file as project source and enforce `rootDir`; resolving the same
specifier through the `node_modules/@abs/shared` workspace symlink is
rootDir-exempt. I added the `paths` entry, got six TS6059 errors, removed it,
and the gate went green. Net result: the preferred placement
(`packages/shared/src/llm/`) works with **zero changes to
`packages/enrichment/tsconfig.json`** — enrichment resolves
`@abs/shared/src/llm` via node_modules (`@abs/shared` is already a declared
dependency). Web keeps an explicit `paths` entry because its
`moduleResolution: "bundler"` config already pins `@abs/shared` that way.
Verified at runtime in both directions (ts-node + `next build`), not just at
typecheck.

**2. 401/403 falls back to direct but does not trip the breaker.** The spec says
not to trip on 401/403, and separately that non-trippable errors "fail
identically on the direct path." For 401/403 that second premise is false: a
rejected *OpenRouter* credential says nothing about the Anthropic key. I split
trip-policy from fallback-policy rather than collapsing them.

Rationale: a mistyped gateway key must not take down a Tier-A app during launch
week, and not tripping means the breaker state stays honest about gateway
*health*. Both behaviours are asserted in the tests.

> **Round 2 correction.** Splitting the two decisions was right, but I got the
> *default* backwards — unrecognised failures defaulted to `permanent`, i.e. no
> fallback, which turned a 402 into a total AI outage. The audit caught it. The
> current five-kind table is in §2 and the fix is written up as C1 in §9. The
> principle stands and is now stated correctly: **fall back unless the failure is
> recognisably provider-independent.**

**3. `hasAnthropicKey()` now means "any usable LLM credential."** It returns
true if **either** `OPENROUTER_API_KEY` or `ANTHROPIC_API_KEY` is set. The
export name and signature are unchanged (six call sites depend on it). The
alternative — keeping it strictly `ANTHROPIC_API_KEY`-only — would mean an
OpenRouter-only deployment silently skips all AI enrichment while the gateway
sits there working, which is exactly the silent degradation this issue exists to
prevent. In practice Zach will have both keys set, so this only affects the
single-key edge case.

**4. Unmapped models now throw on the direct path too.** The spec demands
throwing loudly on an unmapped id. I validate against the table up front, before
any routing decision, so the throw is identical whether the gateway is up or
down. This is technically a behaviour change for a direct-only deployment
(previously any model string passed straight through to Anthropic), but no
caller in the repo passes an unmapped id, and a silent 404 on the fallback path
during an outage is precisely the failure mode called out in the routing
rationale.

**5. Added a timeout on the gateway leg only (default 60s,
`LLM_GATEWAY_TIMEOUT_MS`).** The current code has no timeout anywhere. The spec
requires timeouts and aborts to trip the breaker, which means one has to exist. I
deliberately did **not** add a timeout to the direct leg, so the fallback path is
byte-for-byte the request the old code sent. A hanging gateway is the outage mode
the breaker is for; a hanging Anthropic call behaves exactly as it does today.

**6. `X-OpenRouter-Metadata: enabled` is sent on every gateway request.** It adds
an `openrouter_metadata` object to the response body and nothing else — the
`content` blocks the callers consume are untouched. It is what makes "which
provider actually served this" observable in the smoke test and in
`LlmResult.servingProvider`. Cheap and reversible if it is ever unwanted.

**7. Provider preferences default to `sort: "latency"` + `allow_fallbacks: true`,
with `only` / `zdr` / `data_collection` left unset.** Per the spec's preference
for sorting over a stale hardcoded order array. The three-provider allowlist is
deliberately **not** hardcoded in code — it is a key-level dashboard setting
(spec assumption #5). An over-tight per-request filter that leaves zero eligible
endpoints would turn the gateway into the very outage it exists to prevent. Env
overrides (`OPENROUTER_PROVIDER_ONLY`, `OPENROUTER_ZDR`,
`OPENROUTER_DATA_COLLECTION`) exist so policy *can* be pinned per-request without
a code change.

**8. Left `packages/enrichment/src/enrich.ts:428` untouched.** Its warning reads
`⚠️ ANTHROPIC_API_KEY not set — Firecrawl will use regex parsing only`. With
assumption 3 that warning now only fires when *neither* key is set, so the
wording is incomplete (still literally true). Editing it would pull a
non-transport file into the diff for a log string. Flagging rather than changing.

**9. No dependencies added.** Still plain `fetch`. No SDK, no `openai` package,
no HTTP client.

**10. `cache_control` confirmed out of scope.** Verified by inspection: neither
`ai.ts` sent any `cache_control` before this change, and neither sends one after.
Nothing to preserve. (For a future Phase 2: OpenRouter documents automatic
caching via top-level `cache_control` on the Anthropic, Google Vertex AI, Azure
and Amazon Bedrock providers, and explicit per-block breakpoints across all
Anthropic-compatible providers including Bedrock and Vertex.)

**11. `gates.sh` left unchanged** (`TEST_CMD=""`), per spec assumption #10. The
new tests run under `npm test -w @abs/enrichment`.

---

## 5. OpenRouter doc findings (verified live, 2026-07-30)

### (a) Anthropic-compatible endpoint — **yes, it exists**

`POST https://openrouter.ai/api/v1/messages` — OpenRouter's Anthropic Messages
API. It accepts the native Anthropic request shape (`model`, `messages`,
`max_tokens`, `system`, `temperature`, `top_p`, `top_k`, `stop_sequences`,
`stream`, `tools`, `tool_choice`, `thinking`) and returns the native Anthropic
response shape (`content` blocks, `stop_reason`, `usage.input_tokens` /
`usage.output_tokens`).

**This is the finding that made the diff small.** The OpenAI-compatible
`/api/v1/chat/completions` shape is *not* required, so no request/response
translation layer was needed — the body the two `ai.ts` files already built is
sent unchanged. Only two things differ between the legs:

| | Direct Anthropic | OpenRouter gateway |
|---|---|---|
| URL | `https://api.anthropic.com/v1/messages` | `https://openrouter.ai/api/v1/messages` |
| Auth | `x-api-key` + `anthropic-version: 2023-06-01` | `Authorization: Bearer <key>` |
| Model id | `claude-haiku-4-5-20251001` | `anthropic/claude-haiku-4.5` |

Useful extra: OpenRouter's Messages skin adds a canonical `error.error_type`
alongside Anthropic's lossy `error.type` (which collapses most things to
`api_error`). The classifier reads `error_type` first and falls back to the HTTP
status — this is why 400-with-`context_length_exceeded` is correctly treated as
permanent rather than guessed at.

### (b) Per-request `provider` routing block — **yes, on this endpoint**

The docs list `provider` among the accepted body parameters on
`/api/v1/messages` specifically (not only on chat/completions). Confirmed
sub-fields: `order`, `allow_fallbacks`, `sort`, `only`, `ignore`,
`data_collection`, `require_parameters`, `zdr`, `quantizations`,
`preferred_min_throughput`, `preferred_max_latency`, `max_price`.

So provider preferences **can** be expressed in code — no need to fall back to
"dashboard only." The implementation does send a per-request block, while
deliberately leaving the *allowlist* to the key-level setting (assumption 7).

`sort` accepts exactly `"price"`, `"throughput"`, `"latency"` — verbatim from the
docs: `"price"` — prioritize lowest cost; `"throughput"` — prioritize highest
throughput; `"latency"` — prioritize lowest latency. **`latency` exists**, so the
spec's preference for sorting over a hardcoded order array is satisfied and the
routing choice cannot go stale.

`only` accepts provider slugs (`google-vertex`, `azure`, `amazon-bedrock`) and
also region/tier-suffixed endpoint slugs — docs: *"Each tier has its own endpoint
slug, formed by appending the tier to the provider slug, e.g. `openai/priority`
or `google-vertex/flex`."*

### (c) Published data-policy wording — **verbatim**

On `data_collection` (Provider Routing docs):

> When set to `"deny"`, your requests are only routed to providers that do not
> collect user data. This can also be configured as an account-wide default in
> your privacy settings.

Values, verbatim: `"allow"` (default) — *"allow providers which store user data
non-transiently and may train on it"*; `"deny"` — *"use only providers which do
not collect user data"*.

On ZDR (Zero Data Retention docs):

> Zero Data Retention (ZDR) means that a provider will not store your data for
> any period of time.

> Providers that do not retain your data are also unable to train on your data.
> However we do have some endpoints & providers who do not train on your data but
> *do* retain it (e.g. to scan for abuse or for legal reasons). OpenRouter gives
> you controls over both of these policies.

> If OpenRouter is not able to establish or ascertain a clear policy for a
> provider or endpoint, we take a conservative stance and assume that the endpoint
> both retains and trains on data and mark it as such.

> OpenRouter itself has a ZDR policy; your prompts are not retained unless you
> specifically opt in to prompt logging.

**Per-model-group ZDR enforcement table, verbatim — this is the Vertex / Azure /
Bedrock wording the client conversation needs:**

| Model group | Effect when enabled |
|---|---|
| **Anthropic** | Removes first-party Anthropic endpoints (Bedrock and Vertex remain available) |
| **OpenAI** | Removes first-party OpenAI endpoints (Azure remains available) |
| **Google** | Removes AI Studio endpoints (Vertex remains available) |
| **xAI** | Removes non-ZDR xAI endpoints (the ZDR xAI endpoint remains available) |
| **Non-frontier** | Removes all other non-ZDR endpoints |

On training (Provider Logging docs):

> Wherever possible, OpenRouter works with providers to ensure that prompts will
> not be trained on, but there are exceptions. If you opt out of training in your
> account settings, OpenRouter will not route to providers that train.

On caching vs ZDR:

> OpenRouter has taken the stance that in-memory caching of prompts is *not*
> considered "retaining" data, and we therefore allow endpoints/models with
> implicit caching to be hit when a ZDR routing policy is in effect.

### (d) ⚠️ Finding Zach needs before configuring the key

The published ZDR endpoint list is machine-readable at
`https://openrouter.ai/api/v1/endpoints/zdr`. I queried it for the two models ABS
actually uses. For **both** `anthropic/claude-haiku-4.5` and
`anthropic/claude-sonnet-4.6`:

- ✅ `google-vertex/global`, `google-vertex/europe`, `google-vertex/us-east5` — **on the ZDR list**
- ✅ `amazon-bedrock/global`, `amazon-bedrock/eu-west-1` — **on the ZDR list**
- ❌ `azure/us-east-2` — **NOT on the ZDR list**

**Consequence:** if Zach enables ZDR-only enforcement, Azure silently drops out
of the allowlist and the intended three-provider pool becomes two (Vertex +
Bedrock). That is still redundant enough for the outage scenario, but it should
be a deliberate choice, not a surprise discovered mid-incident. Decide ZDR-vs-Azure
before Monday.

All four endpoints exist for both models (verified via
`/api/v1/models/{id}/endpoints`), and the first-party `anthropic` endpoint is
also present — which is what the direct fallback leg uses.

---

## 6. Manual steps left for Zach

Nothing below was done by the agent — no OpenRouter account access, and the
branch is a hard stop before any deploy or env change.

### A. OpenRouter dashboard (the pre-req everything else waits on)

1. Create/settle the ABS OpenRouter key at <https://openrouter.ai/settings/keys>.
2. Set the **provider allowlist on the key** (spec assumption #5) to the three
   intended providers: **Google Vertex (Global)**, **Azure**, **Amazon Bedrock
   (Global)**. Slugs if a text field is offered: `google-vertex`, `azure`,
   `amazon-bedrock`.
3. **Decide on ZDR before enabling it** — see the §5(d) finding. Per-model-group
   ZDR lives at <https://openrouter.ai/settings/privacy>. Enabling the
   **Anthropic** group removes first-party Anthropic endpoints but keeps Bedrock
   and Vertex; enabling ZDR-only enforcement drops **Azure** for these two models.
4. Confirm the training opt-out on the same privacy settings page.
5. Fund the account / confirm the credit balance. This is no longer
   load-bearing for uptime — a 402 now falls back to direct Anthropic and every
   call still succeeds (see Post-audit fix C1) — but a zero balance silently
   means you are getting none of the multi-provider redundancy you configured,
   with only a one-shot log line to say so. Worth an alert rather than a check.

### B. Verify with the smoke test (this is the acceptance criterion the agent could not run)

```bash
# put OPENROUTER_API_KEY in packages/enrichment/.env first
npm run smoke:openrouter -w @abs/enrichment
```

Expect one `OK` line per provider with the serving provider, resolved model,
latency and token counts. A `FAIL` line means that provider is not actually
reachable on the key's allowlist — fix in the dashboard, not in code. Costs a few
tokens per provider.

Also worth running once against Sonnet, since web generation uses it:

```bash
npm run smoke:openrouter -w @abs/enrichment -- --model claude-sonnet-4-6
```

### C. Environment variables (after B passes)

Set `OPENROUTER_API_KEY` in both places. **Keep `ANTHROPIC_API_KEY` set in both**
— it is the fallback leg, and removing it turns the gateway into a new single
point of failure.

- **Vercel** → `@abs/web` project → Settings → Environment Variables → add
  `OPENROUTER_API_KEY` to Production + Preview → redeploy.
- **Railway** → enrichment worker service → Variables → add `OPENROUTER_API_KEY`
  → redeploy. No build change needed (`ts-node` runs from source).

Optional tuning vars are documented in both `.env.example` files; all have
working defaults and can be left unset.

### D. Rollback lever

If anything looks wrong after cutover, set `LLM_GATEWAY_ENABLED=false` in Vercel
and/or Railway and redeploy. Every call goes straight to Anthropic exactly as it
did before this change — no code revert needed.

---

## 7. Recommendation for a follow-up issue (checkpoint/resume — NOT in this diff)

Spec assumption #4 re-verified against the current code and it still reads true:

- `packages/enrichment/src/intake.ts:298` isolates per-contact failures into
  `failed_contacts` and continues, so a *transient* LLM outage does not kill a run.
- But there is **no resume**: `intake.ts:254` opens the enrich phase with
  `supabase.from('contacts').delete().eq('list_id', job.list_id)` and restarts at
  index 0, and `reclaimStale` (:120-134) requeues a `running` job after a worker
  crash.
- Net: a worker restart mid-run **re-spends the full enrichment cost for that
  list** (Google Places / Firecrawl / Hunter / Apollo all bill per call).

This is a data-flow change and bundling it into a transport diff would destroy
the reviewability that makes this safe to ship two days before launch. Worth its
own issue, sized after Monday.

---

## 8. Drafted share-with-client message (ABS / Nick)

> **Subject: Small reliability upgrade ahead of Monday**
>
> Hi Nick,
>
> One change I wanted to flag before we go live Monday, because it's the kind of
> thing that's invisible when it's working and very visible when it isn't.
>
> The AI features in ABS — the contact extraction that runs when you upload a
> list, and the outreach copy generation — all talk to Anthropic's Claude. Until
> now they talked to Anthropic and only Anthropic. If Anthropic had an outage,
> those two features would have stopped working until it came back, and there'd
> have been nothing on our end to do about it.
>
> We've now put a router in front of that. The same Claude models, the same
> prompts, the same output — but the requests can be served by any of Google,
> Microsoft, or Amazon's hosting of Claude, whichever is fastest and healthy at
> that moment. If the router itself has a problem — it's down, it's slow, or the
> account runs out of credit — that individual request automatically retries
> against Anthropic directly, so it still goes through. Nobody has to notice or
> do anything.
>
> Two things worth knowing:
>
> - **Nothing about the output changes.** Same models, same prompts. If you
>   compared results before and after, you shouldn't be able to tell which is
>   which. That was a hard requirement — we didn't want to be changing behaviour
>   this close to launch.
> - **On your data:** none of these providers train on what ABS sends them. The
>   routing layer doesn't retain your prompts unless we explicitly turn logging
>   on, which we haven't. Google and Amazon's Claude endpoints additionally carry
>   a zero-retention policy, meaning they don't store the request at all. Happy to
>   walk through the specifics if it's useful for anything on your side.
>
> Net effect: one fewer thing that can take ABS down during your first week, and
> a switch we can flip to go straight back to the old setup if we ever need to.
>
> — Zach

*(Note for Zach: the third bullet's ZDR claim is accurate for Vertex and Bedrock
but not Azure — see §5(d). If you enable ZDR-only and Azure drops out, the
message stays true as written. If you keep Azure in the pool without ZDR, soften
"Google and Amazon's Claude endpoints additionally carry a zero-retention policy"
or drop the sentence.)*

---

## 9. Post-audit fixes (round 2)

A cross-vendor GPT-5.5 audit of commit `02485f4` returned **do-not-merge** with
two criticals, both independently re-verified and both real. Everything under
CRITICAL, HIGH and MEDIUM is fixed below. The audit **confirmed** the §5
OpenRouter doc findings (per-request `provider` block on `/api/v1/messages`, the
`X-OpenRouter-Metadata` header and its response shape, both model slugs) — those
are unchanged.

### C1 — a 402 hard-failed every LLM call in the monorepo

`classifyHttpFailure` defaulted unrecognised statuses to `permanent`, which means
*neither* trip *nor* fallback. HTTP 402 (`payment_required`, "the account or API
key has insufficient credits") matched none of the error-type sets and fell
through the status ladder into that default. So: OpenRouter balance hits zero →
every LLM call in the app throws, while a healthy Anthropic key sits unused. The
breaker never opens, because a `permanent` failure does not trip it. A billing
event became a total AI outage. My own SUMMARY §6.A.5 described this exact
scenario and then shipped it.

**Fix — inverted the default in `classify.ts`.** `shouldFallBack()` is now
`kind !== 'permanent'`, and `permanent` requires a *recognised*
provider-independent error type. New `billing` kind (402 / `payment_required` /
`token_limit_exceeded`): does not trip (the pipe is healthy) but does fall back
(the direct leg cannot have this failure). New `unknown` kind for anything
unrecognised: falls back, does not trip.

Permanent is now exactly `context_length_exceeded`, `content_policy_violation`,
`invalid_request`, `max_tokens_exceeded`. Note `token_limit_exceeded` **moved
out** of permanent — it is an OpenRouter-side credit cap that cannot occur on the
direct leg.

Measured before/after on the two `classify.ts` versions:

| Case | commit `02485f4` | fixed |
|---|---|---|
| 402 out of credits | `permanent`, fallsBack=**false** | `billing`, fallsBack=**true** |
| `payment_required` | `permanent`, fallsBack=**false** | `billing`, fallsBack=**true** |
| `token_limit_exceeded` | `permanent`, fallsBack=**false** | `billing`, fallsBack=**true** |
| 404 no-allowed-providers | `permanent`, fallsBack=**false** | `unknown`, fallsBack=**true** |
| 418 unrecognised | `permanent`, fallsBack=**false** | `unknown`, fallsBack=**true** |

### HIGH — 404 "no allowed providers available"

OpenRouter's docs disagree on whether an empty eligible-endpoint set returns 404
or 503. The old code was correct for 503 and hard-failed on 404 — the precise
multi-provider-outage case this project exists to survive, and more likely once
ZDR drops Azure (§5(d)). Fixed by the C1 default inversion, with **no
status-based special case**, as the audit directed: a genuine unknown-model 404
arrives carrying `invalid_request` and is caught by the error-type branch, and
the model table throws on unmapped ids before any request is sent at all.

### C2 — the breaker latched permanently in half-open

`allowsRequest()` set `probeInFlight = true` on the open→half-open transition,
but `probeInFlight` was cleared only in `recordSuccess()` and `open()` — and
`transport.ts` called `recordFailure()` only `if (shouldTrip(failure))`. So a
half-open probe returning any **non-transient** failure (401 from a rotated key,
402, a content-filter 400, a 404) called neither method. The latch stayed set
forever, and the half-open branch had no time-based escape. The gateway was then
silently never attempted again for the rest of the process lifetime: no log, no
error, gates green, `snapshot()` reporting a plausible `half-open`. The app
reverts to direct-Anthropic-only — deleting exactly the redundancy this project
buys — until the Railway worker or a Vercel lambda recycles.

The original `testBreakerTripsOn503` missed it because a 503 probe *is*
transient, so it routed through `recordFailure()` → `open()`, which happens to
clear the latch. The one covered case was the one that worked.

**Fix, both halves as directed:**
1. `transport.ts` — the `if (shouldTrip(...))` now has an `else` calling a new
   `breaker.recordProbeAbandoned()`, which clears `probeInFlight` and, if the
   state is `half-open`, calls `open()` to restart the cooldown.
2. `breaker.ts` — the half-open branch of `allowsRequest()` self-heals
   regardless: if the slot has been held for `>= cooldownMs * 2`, it is
   reclaimed and a fresh probe is allowed. `openedAt` is re-stamped on escape so
   this re-arms rather than free-running on every subsequent call.

### MEDIUM — gateway timeout did not cover the body read

`clearTimeout(timer)` sat in a `finally` that closed before `res.text()` /
`res.json()`. `fetch` resolves on headers, so a stalled response body fell
through to undici's 300s `bodyTimeout` — 5x the value an operator thinks they
set. The `try` now encloses the body reads, so the `AbortController` still
governs the stream.

### MEDIUM — a 403 guardrail block told the operator to rotate a good key

403 mapped unconditionally to `auth`, so a guardrail/moderation block emitted
"OpenRouter rejected the credential — check OPENROUTER_API_KEY". New
`isCredentialFailure()` gates that warning on `status === 401 || errorType ===
'authentication'`. A bare 403 still falls back (it is not provably
provider-independent) but warns nothing. Separately, a `billing` failure now
emits its own distinct one-shot warning pointing at
<https://openrouter.ai/credits> rather than at the key.

### MEDIUM — smoke test compiles (it is in no gate)

`tools/` is outside `include: ["src/**/*.ts"]`, so nothing typechecked it and its
first run would have been Monday against a live billable key. Verified two ways,
zero spend:

```
$ env -u OPENROUTER_API_KEY npx ts-node --typeCheck packages/enrichment/tools/openrouterSmokeTest.ts
OPENROUTER_API_KEY is not set.
Add it to packages/enrichment/.env (or export it) and re-run.
This script makes real, billable OpenRouter requests — it cannot run without a key.
exit=1
```

No compile error, fail-fast branch hit, exit 1 as intended. I then exercised the
*full* runtime path — arg parsing, the provider loop, the per-provider fresh
breaker, error formatting, exit code — with a fake key against an unreachable
base URL, again with zero spend:

```
$ OPENROUTER_API_KEY=fake OPENROUTER_BASE_URL=http://127.0.0.1:9/api/v1 \
  LLM_GATEWAY_TIMEOUT_MS=3000 npx ts-node --typeCheck .../openrouterSmokeTest.ts
OpenRouter smoke test — model claude-haiku-4-5-20251001, 3 provider(s), 1 request each

  google-vertex    FAIL OpenRouter transport error: fetch failed — no ANTHROPIC_API_KEY set...
  azure            FAIL OpenRouter transport error: fetch failed — no ANTHROPIC_API_KEY set...
  amazon-bedrock   FAIL OpenRouter transport error: fetch failed — no ANTHROPIC_API_KEY set...
```

All three providers independently attempted — confirming the per-provider fresh
breaker works and one dead provider does not mask the ones after it.

### MEDIUM — doc/config corrections

- **`OPENROUTER_SORT` now accepts `exacto`** (verified as a real `ProviderSort`
  value in OpenRouter's docs: *"Default provider sort preference (price,
  throughput, latency, exacto)"*), and an **unrecognised value warns once**
  instead of silently coercing to `latency`. A typo is a misconfiguration, not
  an intent.
- **`skipReason: 'no ANTHROPIC_API_KEY'` → `'no LLM credential'`** in
  `rebrandDetector.ts:62` and `nameFinder.ts:121`. Unlike the `enrich.ts:428` log
  line, this string lands in the **client-visible enrichment CSV** and would have
  been wrong under an OpenRouter-only deployment.
- **Overstated web-side breaker coverage corrected** in §2 above and in the
  client message in §8. The breaker is process-wide state: it works as designed
  on the long-lived Railway worker, but `apps/web` spreads calls across
  short-lived Vercel lambda instances that each start `closed` at zero, so web
  will mostly not trip. What protects web on every call is the **per-request
  fallback**, not the breaker. §2 now says this plainly, and the client message
  no longer implies a self-healing system-wide switch.

### Still open (deliberately not done)

The audit's **Optional / defence-in-depth** item — wrapping the `callClaude`
calls at `rebrandDetector.ts:89` and `nameFinder.ts:144` in the try/catch shape
their three sibling call sites use — is **not** in this diff. It is outside the
CRITICAL/HIGH/MEDIUM scope I was asked to fix, it touches non-transport provider
logic, and the audit itself notes it is "largely mooted by the CRITICAL 1 fix".
Recommend folding it into the checkpoint/resume follow-up issue (§7) rather than
widening a transport diff that is already under adversarial review.

### Round-2 verification

| Check | Result |
|---|---|
| `./gates.sh` | **PASS** — lint: pass, typecheck: pass |
| `npm test -w @abs/enrichment` | **PASS**, exit 0 — **151 assertions**, 0 failures (was 94) |
| `npx next build` | **PASS**, compiled successfully |
| `npm run build -w @abs/enrichment` | **PASS**, exit 0 |
| Smoke-test compile + full runtime path | **PASS**, zero spend |

**The new tests are genuine regression tests, not tautologies.** I reverted
`breaker.ts` and `transport.ts` to their state at commit `02485f4` and re-ran:
**11 assertions failed**, including `breaker closed after a healthy probe —
half-open` and `gateway is attempted again after the next cooldown` for all three
non-transient probe failures, plus `stuck probe slot is reclaimed after 2x
cooldown`. Restored and re-verified green. The C1 classifier change was proven
separately with the before/after table above, run against both versions of
`classify.ts`.

New coverage added this round (57 assertions):
- 402 / `payment_required` falls back on five consecutive calls and never trips
- `token_limit_exceeded`, 404-no-allowed-providers, bare 400, and an
  unrecognised 418 all fall back
- each of the four `permanent` error types still refuses the fallback
- half-open probe failing with 401, with a content-filter 400, and with a 402 —
  each asserts the gateway is attempted again after the next cooldown and that a
  recovered gateway resumes serving
- stuck-probe-slot self-heal after 2x cooldown, and that it re-arms
- 403 falls back but emits no credential warning; 401 does emit one
- 402 emits a credits warning, not a key warning
- `OPENROUTER_SORT` accepts all four values, warns once on a typo, does not
  repeat the warning
