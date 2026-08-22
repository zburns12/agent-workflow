# Spec: ABS / atlas-campaign-select

- Linear issue: https://linear.app/lysten/issue/LYS-500/atlas-campaign-integration
- Repo: ~/code/abs/enrichmentPipeline · module: repo root (changes in apps/web) · tier: A
- Routing: clarity=med (approach exists but several judgment calls) blast=high (triggers real outbound phone calls to client contacts; touches the live-call gate) failure-cost=high (a wrong campaignId or broken gate passes gates.sh silently) → T3 + Codex review
- Branch: agent/abs-atlas-campaign-select
- Worktree root: /Users/zachburns/code/.worktrees/abs/atlas-campaign-select

## Task

In the list-detail call flow, let the user pick which Atlas campaign a call run uses, instead of the single hardcoded `ATLAS_CAMPAIGN_ID` env value. Fetch the available campaigns from Atlas (`GET /campaign`, verified live per `docs/atlas/api-notes.md`), show them as a selector in the existing call modal, and send each contact's name and phone to `POST /campaign/createSchedule` with the selected `campaignId`. Script, persona, voice, and knowledge are configured on the Atlas side — per the client, our tool's payload is just campaign + contact name + contact phone.

## Definition of done

- [ ] `apps/web/lib/atlas.ts` gains a server-only `listCampaigns()` that GETs `https://api.youratlas.com/v1/api/campaign` with the `api-key` header, unwraps the OData `value` array, and returns `{ id, name }[]` mapped from `RowKey` / `Name`. Failure or empty → returned as an error/empty state, never a throw across the boundary.
- [ ] `PlaceCallInput` gains a required `campaignId`; `placeCall` uses it instead of reading `process.env.ATLAS_CAMPAIGN_ID` (atlas.ts:40).
- [ ] `buildCallPreview` (lib/call.ts) includes `campaigns` and `defaultCampaignId` (the env `ATLAS_CAMPAIGN_ID` when it appears in the fetched list, else none) in `CallPreview`; `callList` and `runCallAction` accept and thread `campaignId` through to `placeCall`.
- [ ] Call modal in `ListDetail.tsx` shows a campaign `<select>` (labelled by campaign name). The confirm button is disabled until a campaign is selected. The script-pill picker is removed from the call modal and `customerInfo` is no longer sent — the Atlas payload per contact is `campaignId`, `customerPhoneNumber` (E.164), `customerName` only.
- [ ] Gating split: the Make Call / Atlas Call buttons require only `ATLAS_API_KEY` (no longer `ATLAS_CAMPAIGN_ID`); live-vs-simulate mode likewise keys off the API key. `atlasReady()` callers updated consistently — the demo-runbook expectation "button disabled until env is set" now means the API key.
- [ ] If the campaign fetch fails or returns zero campaigns, the modal shows the error/empty state and calling is impossible (confirm stays disabled) — it must NOT silently fall back to env and dial.
- [ ] NO live Atlas calls are placed while implementing or verifying this task, and no writes to any Atlas campaign/agent management endpoint (`PUT /agent/...`, create-campaign, set-campaign-status) — the client owns the existing campaigns; read-only.
- [ ] `./gates.sh` passes in the worktree (run from repo root).
- [ ] `/Users/zachburns/code/.worktrees/abs/atlas-campaign-select/.agent/SUMMARY.md` written: what changed, gate results, assumptions encountered beyond this spec, and a drafted share-with-client message. That path is the WORKTREE ROOT, spelled absolutely on purpose — a relative `.agent/` from a subdirectory lands where the orchestrator's completion watch never sees it (LYS-493).
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.
- [ ] Final step, after everything above: **commit your work to the branch**, then run `~/code/agent-workflow/phase2-kit/bin/announce-done.sh abs/atlas-campaign-select finished` (or `gates-failed` if gates are still red after your one retry). A branch with uncommitted work is not done (LYS-482). Before announcing, confirm both halves yourself: `git log --oneline` shows your commit(s), and the SUMMARY.md path above exists exactly as written.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the conservative judgment call and record it in `.agent/SUMMARY.md`.
- Follow AGENTS.md. Minimal diff: expected surface is `lib/atlas.ts`, `lib/call.ts`, `app/lists/[id]/callActions.ts`, `app/lists/[id]/page.tsx` (gating), `app/lists/[id]/ListDetail.tsx` (modal). Nothing else.
- `ATLAS_API_KEY` stays server-only — never import atlas.ts into a Client Component; campaigns reach the client only inside the preview payload (mirror how `buildSendPreview` ships `templates`).
- Leave the `SCRIPTS` constants, AI-generate panel, and email flows untouched; only the call modal's use of scripts is removed.
- Do NOT add dependencies. Do NOT touch auth/middleware, migrations, or SendGrid gating. Do NOT commit anything under `**/data/`, `**/intake/`, `**/output/` (PII).
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop and write what you tried and the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `apps/web/lib/send.ts` (`buildSendPreview` returning `templates[]`) + the `<select>` at `ListDetail.tsx:659` — the preview-payload + dropdown pattern to copy for campaigns.
- `apps/web/lib/atlas.ts` — house style for the Atlas client (env handling, error strings, response tolerance).
- `apps/web/app/lists/[id]/callActions.ts` — the `{ ok, error }` server-action convention to keep.
- `docs/atlas/api-notes.md` — verified request/response shapes, incl. the OData `value` wrapper and `RowKey` = campaignId.

## Assumptions (made by the spec-writer — review these first)

1. "Send contact information" → `customerName` = full `contact_name` string (existing fallback chain `contact_name || company_name || 'there'` kept); no first/last split, `customerLastName` unused → contacts.contact_name is a single free-text column; splitting is guesswork.
2. Capture says the tool provides ONLY name + phone → dropped `customerInfo` (the rendered script) from the payload and removed the script picker from the call modal → scripts/persona live in Atlas per the capture; the change is reversible and the script code remains for other flows. This supersedes `docs/atlas/integration-proposal.md`'s write-scripts-to-Atlas direction.
3. Campaign selection is per-run and ephemeral (not persisted to the DB; no calls/audit table added) → capture doesn't ask for persistence; adding schema would force migration review.
4. Which campaigns to offer → all campaigns returned by `GET /campaign`, no active-status filtering → no status field is documented/verified in the API notes.
5. `ATLAS_CAMPAIGN_ID` env → demoted to default dropdown selection when present in the fetched list, kept in `.env.example` → removing it entirely would break the deployed default behavior without a client decision.
6. Live verification is out of scope: worker verifies via gates + UI in simulate mode (no keys in the worktree). Real-call verification happens at Zach's review against a tool-owned test campaign — the client's campaign is read-only per api-notes.md.
