# LYS-500 — Atlas campaign selection in the call flow

Branch: `agent/abs-atlas-campaign-select` · worktree `/Users/zachburns/code/.worktrees/abs/atlas-campaign-select`

## What changed

**`apps/web/lib/atlas.ts`**
- Added `AtlasCampaign { id, name }`, `ListCampaignsResult`, and server-only
  `listCampaigns()`: `GET https://api.youratlas.com/v1/api/campaign` with the `api-key`
  header, `cache: 'no-store'`, unwraps the OData `value` array, maps `RowKey` → `id` and
  `Name` → `name`. Rows with no id are dropped (they can never be dialed). Never throws —
  network/HTTP/parse failures come back as `{ ok: false, error }`; a bare-array response is
  tolerated in case the OData wrapper ever goes away.
- `PlaceCallInput` is now `{ campaignId, phone, name }` — `campaignId` required, `lastName`
  and `info` removed. `placeCall` no longer reads `process.env.ATLAS_CAMPAIGN_ID`; the POST
  body is exactly `campaignId` / `customerPhoneNumber` (E.164) / `customerName`.
- `atlasReady()` now requires only `ATLAS_API_KEY`.

**`apps/web/lib/call.ts`**
- `CallPreview` gains `campaigns: AtlasCampaign[]`, `defaultCampaignId: string | null`,
  `campaignError: string | null`. `buildCallPreview` fetches campaigns when the API key is
  present; `defaultCampaignId` is `ATLAS_CAMPAIGN_ID` **only when that id is still in the
  fetched list**, else `null`.
- `callList(listId, campaignId, contactIds?)` — script params gone. Before any live dialing
  it re-validates the client-supplied `campaignId` against a fresh `listCampaigns()`; an
  unreadable campaign list or an unknown id throws (→ `{ ok:false, error }`) and places zero
  calls. No env fallback exists anywhere in the path.
- Removed the now-unused `getScript()`. `SCRIPTS`, `DEFAULT_SCRIPT_ID`, `render`, and the
  `scripts`/`defaultScriptId` preview fields are untouched and still shipped (kept so the
  change is reversible and the email/AI-generate flows are unaffected).

**`apps/web/app/lists/[id]/callActions.ts`** — `runCallAction(listId, campaignId, contactIds?)`,
same `{ ok, error }` convention.

**`apps/web/app/lists/[id]/ListDetail.tsx`** — call modal now has an "Atlas campaign"
`<select>` (labelled by campaign name, `"Select a campaign…"` placeholder). Replaced
`scriptId`/`genScript` state with a single `campaignId`. Three mutually exclusive states:
fetch error (red box, verbatim server message), zero campaigns (amber "create one in the
Atlas portal"), or the picker. Confirm is disabled unless `campaignId` is set **and**
`callable > 0`, `runCall()` also early-returns on an empty selection, and the red live-call
warning now names the selected campaign. Script-pill picker, script preview, and
"Generate New Script" removed from this modal only.

**`apps/web/app/lists/[id]/page.tsx`** — comment only; `callEligible` picks up the new
API-key-only `atlasReady()` automatically.

Beyond the spec's named surface (both forced, both minimal):
- **`apps/web/app/lists/[id]/generateActions.ts`** — `placeCallAction` **and**
  `atlasStatusAction` deleted (see audit finding 1 below). `generateOutreachAction` is all
  that remains in the file; the `placeCall`/`atlasReady` imports went with them.
- **`apps/web/.env.example`** + **`docs/demo-runbook.md`** — the runbook said the Call button
  stays disabled until `ATLAS_CAMPAIGN_ID` is set, which is now false. Both updated to say
  API key gates the button and `ATLAS_CAMPAIGN_ID` is an optional preselection only.

## Cross-vendor audit (Codex) — two confirmed majors, both fixed

**1. `placeCallAction` was a live call-placement endpoint that bypassed campaign
validation.** It was dead code by reference count, but an exported `'use server'` function
is a callable server endpoint regardless of whether any component imports it — a client
could invoke it directly, and it forwarded an unvalidated `campaignId` straight to
`placeCall`, routing around the `listCampaigns()` re-validation in `callList`. That made the
"no env fallback, campaign always validated" property UI-and-convention deep rather than
enforced. **Fix:** deleted `placeCallAction` entirely. Verified by grep that it had zero
callers first. `atlasStatusAction` was equally unreferenced (and leaked missing-env-var
names to any caller), so it went too — the call button's readiness already comes from the
server-rendered `callEligible` prop on the page. A comment records why both are gone.
Call placement now has exactly one path: `runCallAction` → `callList`.

**2. `callList`'s per-contact `catch` swallowed campaign-level failures.** A fault that
fails *every* contact identically — most realistically the selected campaign being deleted
in the window between the preflight `listCampaigns()` check and the first `createSchedule`,
so every POST 404s — produced `{ placed: 0, failed: N }`, which `runCallAction` returned as
`ok`. The modal then rendered its success view ("0 calls placed") and the user would read a
totally failed run as done. **Fix:** capture the first per-contact error message; if the run
ends with `placed === 0 && failed > 0`, throw with that message so `runCallAction` returns
`{ ok: false, error }` and the modal shows the red error box. Per-contact tolerance is
unchanged for runs with at least one success — one unreachable number still doesn't abort
the batch. `callList`'s docstring now states that it can throw.

## Gate results

`./gates.sh` from the repo root: **lint pass, typecheck pass** (test command is empty in
this repo), re-run and still green after the two audit fixes. No retry was needed — the very
first run failed only because the worktree had no `node_modules`; `npm install` fixed it and
left `package-lock.json` unmodified. No dependencies added.

## Assumptions / judgment calls beyond the spec

1. **`campaignError` added to `CallPreview`.** The DoD names only `campaigns` and
   `defaultCampaignId`, but "the modal shows the error/empty state" needs the message to
   cross the boundary. Empty-vs-error are rendered as distinct states.
2. **Server-side campaign re-validation in `callList`.** The spec only required the UI to
   disable confirm. Since `campaignId` now arrives from the client on a path that dials real
   phones, the server re-checks it against a live `GET /campaign` before the first call. A
   failed campaign fetch at run time means **no calls placed** (fails closed).
3. **"Generate New Script" removed from the call modal** (not just the pill picker). Reading
   "only the call modal's use of scripts is removed" literally: with `customerInfo` gone, a
   Generate button in that modal would tell the user their script shapes the call when it
   cannot. `genControls` itself, the send-modal generate flow, and `SCRIPTS` are untouched.
4. **`info`/`lastName` deleted from `PlaceCallInput`** rather than left optional, so the
   three-field payload is structurally enforced instead of convention.
4b. **A fully-failed run is an error, not a result** (audit finding 2). A partially-failed run
   is still a result — `failed` is reported in the modal's stat row as before.
5. **Stale `ATLAS_CAMPAIGN_ID` never preselects.** If the env id isn't in the fetched list,
   the picker starts empty — an id Atlas no longer knows about must not be confirmable.
6. **`mode: 'simulate'` is now unreachable through the UI** — the Call button requires the
   API key and live mode keys off the same check. It was already effectively unreachable
   before (the button required both env vars). The branch is kept as a defensive no-op.
7. **Not persisted.** Campaign choice is per-run and ephemeral; no schema/migration touched.
8. **No status filtering** — every campaign `GET /campaign` returns is offered.

## Verification performed

- Gates green (lint + typecheck), before and after the audit fixes.
- Grepped for callers of `placeCallAction` / `atlasStatusAction` before deleting: zero
  references outside their own definitions. `generateOutreachAction` (still imported by
  `ListDetail.tsx:8`) was left alone.
- **Zero Atlas network calls made.** No API key exists in this worktree, no live call was
  placed, and nothing writes to any Atlas management endpoint (`PUT /agent/...`,
  create-campaign, set-campaign-status) — `listCampaigns()` is a read-only GET.
- Live/UI verification is **not** done and is out of scope per the spec: with no
  `ATLAS_API_KEY` the Call button never renders, so the new modal can't be exercised
  locally. **Needs a review-time check against a tool-owned test campaign** (never the
  client's "Telecommunications" campaign): open the call modal, confirm the dropdown lists
  the account's campaigns, confirm the button stays grey until one is picked, then place one
  call to a safe number and verify Atlas received `campaignId` + name + phone only.

## Draft message for the client

> Quick update on the phone-AI piece: you can now choose which Atlas campaign a call run
> uses, right in the app. When you hit "Make Call" on a list, the modal pulls your live
> campaign list straight from Atlas and you pick the one you want — no more single campaign
> hardcoded into our configuration.
>
> Per our conversation, everything about how the call sounds stays on your side: the script,
> persona, voice, and knowledge all live on the Atlas campaign. All we hand over per contact
> is the campaign you selected plus that contact's name and phone number. We don't read,
> create, or change anything in your Atlas campaigns — we only list them so you can choose.
>
> The confirm button stays disabled until a campaign is selected, and if we can't reach Atlas
> or your account has no campaigns yet, the modal says so and no calls can be placed. There's
> no silent default.
>
> Still open on our side before a live run: a from-number, and one test campaign of our own
> so we can validate end-to-end without touching your Telecommunications campaign.

## Status

Stopped at the branch — committed, **not** pushed, not merged, not deployed.
