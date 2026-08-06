# Spec: ABS / openrouter-transport

- Linear issue: https://linear.app/lysten/issue/LYS-461
- Repo: `~/code/abs/enrichmentPipeline` · module: repo root (monorepo) · tier: **A**
- Routing: clarity=high blast=high failure-cost=high → **T3** (Opus via Claude Code) + Codex review
- Branch: `agent/abs-openrouter-transport`

## Task

Move every LLM call in the ABS monorepo off the hardcoded direct-Anthropic
transport and onto OpenRouter, with a circuit breaker that falls back to direct
Anthropic when the gateway is unhealthy — so an Anthropic-first-party outage
during ABS's launch week (Monday 2026-08-03) does not take out list intake or
outreach generation. Scope is **Phase 1 of LYS-461 only** (transport + breaker +
smoke test). Behaviour must be unchanged when the gateway is healthy: same
prompts, same models, same outputs, same graceful-skip semantics.

The repo does **not** use the Anthropic SDK. Every LLM call goes through one of
two near-identical hand-rolled `fetch` wrappers:

- `packages/enrichment/src/ai.ts` → `callClaude()`, `hasAnthropicKey()`,
  `parseJsonLoose()`, `HAIKU`. Callers: `providers/aiExtractor.ts`,
  `providers/rebrandDetector.ts`, `providers/nameFinder.ts`,
  `llmNormalizer.ts` (via injectable `ClaudeCall`), `enrich.ts` (key check only).
- `apps/web/lib/ai.ts` → same shape plus `SONNET`. Callers: `lib/generate.ts`
  (outreach generation), `lib/selection.ts` (contact-selection tie-break).

Both POST to `https://api.anthropic.com/v1/messages` with `x-api-key` +
`anthropic-version: 2023-06-01`. That is the entire transport surface — two
files, ~50 lines each. The work is to collapse those two into one shared
transport module and add routing + breaker behind the same call signatures.

## Definition of done

- [ ] **Inventory recorded** in `.agent/SUMMARY.md`: every call site, the env var
      locations (local `.env.example` ×2, Railway worker, Vercel web, CI if any),
      and any call site not listed above that turns up.
- [ ] **One transport module** is the only code that knows about HTTP transport,
      base URLs, auth headers, or provider names. Both `ai.ts` files become thin
      re-export/adapter shims over it — their **exported signatures do not
      change** (`callClaude` in enrichment returns `string | null` and returns
      `null` with no key; in web it returns `string` and throws with no key —
      preserve both behaviours exactly, callers depend on the difference).
      Module carries no `@abs/*`, Supabase, or Next.js imports so it can be
      lifted into a shared internal package later.
- [ ] **Model ID mapping table** — explicit lookup, both directions
      (`claude-haiku-4-5-20251001`, `claude-sonnet-4-6` → OpenRouter ids and
      back). No string munging. **Throw loudly on an unmapped model** rather
      than passing an id through — an unmapped id silently 404s on the fallback
      path, which is exactly the failure the breaker exists to prevent.
- [ ] **Circuit breaker**: trips to direct Anthropic after N consecutive gateway
      failures (default 3), with cooldown, half-open probe, and reset on success.
      `N`, cooldown ms, and an on/off kill switch are env-configurable with
      working defaults so an unset env behaves sensibly.
- [ ] **Error classification** is explicit and tested by inspection: trip on
      connection errors, timeouts, aborts, 5xx (incl. 502/503/504) and 429 from
      the gateway itself. Do **not** trip on 400, 401/403, 404-model,
      context-length, or content-filter errors — those fail identically on the
      direct path and would flap the breaker.
- [ ] **Env**: both `OPENROUTER_API_KEY` and `ANTHROPIC_API_KEY` documented in
      `apps/web/.env.example` and `packages/enrichment/.env.example` with
      comments matching the existing style in those files. Behaviour when keys
      are missing: **enrichment keeps its current graceful-skip semantics**
      (no key → provider skipped, never an error — see AGENTS.md "any missing
      provider key means that provider is skipped"); **web keeps its current
      throw-with-clear-message**. Missing `OPENROUTER_API_KEY` alone must fall
      straight through to the direct path, not fail.
- [ ] **Smoke-test script** (new, under `packages/enrichment/tools/` per the
      repo's "one-off/recovery scripts" convention, or `scripts/` at root if
      more natural for both apps): makes one real request per allowlisted
      provider and prints serving provider, resolved model, latency, and token
      counts. Must fail fast with a clear message when `OPENROUTER_API_KEY` is
      absent. **Do not** run it against a full input file.
- [ ] **Breaker/mapping tests** in the style of
      `packages/enrichment/src/llmNormalizer.test.ts` (plain ts-node script,
      injected fake transport, no network, exits 0/1): breaker trips on a
      simulated gateway 503; a simulated 400 does **not** trip it; an unmapped
      model throws; the direct path returns a valid response. Wire them into
      `npm test -w @abs/enrichment` alongside the existing probe.
- [ ] `./gates.sh` passes in the worktree, run from repo root. Both tsc projects
      must be green (see the rootDir landmine in Constraints).
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, assumptions
      encountered beyond this spec, the OpenRouter doc findings (below), the
      manual steps left for Zach, and a **drafted share-with-client message**
      (ABS / Nick — plain language, no internal jargon).
- [ ] **STOP at the branch.** Do not merge, do not push to main, do not deploy,
      do not touch Railway or Vercel env settings.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the
  conservative judgment call and record it in `.agent/SUMMARY.md`.
- Follow `AGENTS.md`. Minimal diff: touch nothing unrelated to transport.
- **Transport only.** No prompt text, model version, chunking, waterfall
  ordering, or enrichment-output changes. The diff should be reviewable as
  "same requests, different pipe."
- **Verify OpenRouter behaviour against live docs before choosing a shape.** Do
  not build from memory. Specifically resolve: (a) whether OpenRouter exposes an
  Anthropic-compatible `/v1/messages` endpoint that preserves the existing
  request/response shape, or whether the OpenAI-compatible
  `/api/v1/chat/completions` shape is required; (b) whether the `provider`
  routing block (`allow_fallbacks`, `sort`, `data_collection`) can be passed
  per-request on the chosen endpoint. If it cannot, provider preferences are set
  at the key level in the dashboard instead — say so plainly in SUMMARY.md, do
  not fake it in code. Record the exact data-policy wording OpenRouter publishes
  for Vertex / Azure / Bedrock; it is going into a client conversation.
- **Prefer OpenRouter's latency/throughput sorting over a hardcoded order
  array** if the parameter exists, so the choice does not go stale.
- **rootDir landmine (read before creating the module).** `packages/enrichment/
  tsconfig.json` sets `rootDir: "src"` and enrichment imports `@abs/shared`
  **nowhere** today; `apps/web` imports it at runtime (`resolveRepId`). A new
  runtime import of shared `.ts` source from enrichment can fail the enrichment
  tsc gate with TS6059. Preferred placement: `packages/shared/src/llm/`, **not**
  re-exported from `packages/shared/src/index.ts` (keeping the types barrel
  client-safe — `@abs/shared` is imported by Client Components), with explicit
  tsconfig `paths` entries in both projects. If that cannot be made green with a
  minimal tsconfig change, fall back to `packages/enrichment/src/llm/` with a
  `paths` entry from web, and record the fallback and why in SUMMARY.md. Do not
  spend the run fighting module resolution — either shape is acceptable, one
  module is the requirement.
- Do NOT add dependencies. This is `fetch` today and should stay `fetch` — no
  SDK, no `openai` package, no HTTP client. If you believe a dep is genuinely
  required, stop and write why in SUMMARY.md instead of adding it.
- Do NOT touch auth, Supabase migrations, `apps/web/middleware.ts`, or SendGrid
  live-send gating. Do NOT commit anything under `**/data/`, `**/intake/`,
  `**/output/`, or `**/ui/mockup.html` (real client PII).
- Do NOT run the enrichment pipeline against a full input file; use `--limit N`.
  Live provider calls cost real money.
- If gates fail: fix using the failure output, retry ONCE. If still failing,
  stop and write what you tried and the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `packages/enrichment/src/ai.ts` — the transport being replaced; preserve its
  `null`-on-no-key contract and the `CallCounter` increment hook.
- `apps/web/lib/ai.ts` — the web twin; preserve its throw-on-no-key contract and
  the `SONNET` default.
- `packages/enrichment/src/llmNormalizer.ts` — the dependency-injection pattern
  (`export type ClaudeCall = typeof callClaude`, call injected as a parameter
  defaulting to the real one). Use exactly this for making the breaker testable.
- `packages/enrichment/src/llmNormalizer.test.ts` — the test idiom: plain
  ts-node script, `check(name, cond, detail)`, injected mock, no network,
  exit 0/1.
- `packages/enrichment/src/providers/*.ts` — the "missing key is a skip, not an
  error" convention that the enrichment side must keep.
- `packages/enrichment/.env.example` — the env-documentation comment style.

## Assumptions (made by the spec-writer — review these first)

1. **Issue assumption #2 is wrong: there is no Anthropic SDK.** Both call paths
   are hand-rolled `fetch` to `/v1/messages`. → Spec targets the two `ai.ts`
   files directly. This makes Phase 1 much smaller than the issue implies —
   roughly two files plus a new module, not an SDK migration.
2. Issue assumption #1 understates the call sites: LLM calls originate in **five**
   enrichment places (aiExtractor, rebrandDetector, nameFinder, llmNormalizer,
   plus the `hasAnthropicKey` gate in enrich.ts) and **two** web places
   (generate, selection) — but all seven funnel through the two `ai.ts` wrappers.
   → Changing the two wrappers covers everything; the inventory step still runs
   to catch anything added since.
3. Issue asks to "scope both" Phase 1 and checkpoint/resume, but its own
   acceptance criteria demand a **transport-only diff**. These contradict. →
   Resolved as: **Phase 1 implemented, checkpoint/resume investigated and
   written up but NOT implemented in this diff.** Bundling a data-flow change
   into a transport diff destroys the reviewability that makes this safe to ship
   two days before launch. Findings below feed a follow-up issue.
4. **Checkpoint/resume finding (pre-answered so the worker doesn't re-derive
   it).** `packages/enrichment/src/intake.ts` already isolates per-contact
   failures — a provider error on one record increments `failed_contacts` and
   the run continues, so a *transient* LLM outage does not kill a run. But there
   is **no resume**: the enrich phase opens with
   `supabase.from('contacts').delete().eq('list_id', ...)` and restarts at index
   0, and `reclaimStale` re-queues a `running` job after a worker crash. So a
   worker restart mid-run re-spends the full enrichment cost for that list. →
   Worth a separate issue; not in this diff. Worker should confirm this still
   reads true and put it in SUMMARY.md as a recommendation.
5. **The three-provider allowlist is an OpenRouter dashboard/key-level setting
   Zach must do by hand** (Vertex Global, Azure, Bedrock Global) — an agent has
   no access to that account. → The worker documents the exact steps in
   SUMMARY.md as a Zach pre-req; the "smoke test runs clean against all three"
   acceptance criterion cannot be satisfied by the worker and moves to Zach's
   verification. Same for "hover the shield icons": the worker records the
   published doc wording instead, since it cannot hover an authed dashboard.
6. No `OPENROUTER_API_KEY` exists anywhere in the repo or env examples today.
   → The worker builds and tests the breaker against a **simulated** gateway
   (bad base URL / forced 503 via the injected transport), and the live
   three-provider smoke run is Zach's step.
7. The issue's `cache_control` item (Phase 2) → **out of scope**: the current
   requests send no `cache_control` at all, so there is nothing to preserve.
   Noted in SUMMARY.md rather than invented.
8. Placement of the new module was ambiguous ("liftable into a shared internal
   package later"). → Chose `packages/shared/src/llm/` with an explicit fallback
   (see Constraints), because shared is the only workspace both apps already
   resolve, and kept it out of the `index.ts` barrel because Client Components
   import `@abs/shared`.
9. Repo currently sits on branch `feat/template-picker-dropdown`, not `main`. →
   Worktree cuts from **`main`**, so unrelated in-flight template work stays out
   of this diff.
10. `gates.sh` has `TEST_CMD=""` (no tests in the gate). → New tests are wired
    into `npm test -w @abs/enrichment` and run manually by the worker, with the
    result recorded in SUMMARY.md. Changing `gates.sh` to include the test
    command is **not** in scope for this task.

## Routing rationale

- **Clarity: high** — the issue is unusually well specified and the transport
  surface turned out to be two small files.
- **Blast radius: high** — every LLM path in a Tier-A client app, two days
  before that client's launch. A silent transport bug degrades list intake and
  outreach generation simultaneously.
- **Failure cost: high** — the failure modes here (unmapped model id on the
  fallback path, breaker flapping on 400s, gateway becoming an unmitigated new
  SPOF) all **pass gates cleanly** and only show up during the outage the work
  exists to survive.

Highest axis wins → **T3**, plus a Codex cross-vendor review of the diff before
it reaches Zach, per the Tier-A rule.
