# Spec: ABS / main-list-export

- Linear issue: https://linear.app/lysten/issue/LYS-499/add-export-for-main-list-page
- Repo: ~/code/abs/enrichmentPipeline · module: repo root (change is in apps/web) · tier: A
- Routing: clarity=high blast=low (isolated client component, read-only feature) failure-cost=med (a wrong/missing-row export passes gates but is a client deliverable) → T2
- Branch: agent/abs-main-list-export
- Worktree root: /Users/zachburns/code/.worktrees/abs/main-list-export

## Task

On the list detail page (`/lists/[id]`), add an "⬇ Export CSV" button to the page-header action cluster that downloads **all entries in the list** — enriched or not, emailed or not — including each entry's enrichment status and send/open status. Today the only export lives inside the opened/not-opened segment bar and hard-filters to contacts with `sendStatus === 'sent'`, so a full-list export is impossible. Design intent for a header-level Export CSV is already recorded in `docs/claudeDesignPrompt.md` (VIEW 2 header) and the client mockup (`packages/enrichment/ui/buildMockup.ts:195-199`, "Exporting all N companies").

## Definition of done

- [ ] Header action cluster of `apps/web/app/lists/[id]/ListDetail.tsx` (the flex div at ~line 384 holding Report / Recompute / Make Call / Send List) gains an "⬇ Export CSV" button, placed next to "▤ Report". Always visible (not gated on a segment filter).
- [ ] Clicking it exports **the full `rows` prop** — every contact in the list, ignoring the active stat filter, search box, and status dropdown, and with NO `sendStatus === 'sent'` filter.
- [ ] Columns: Company, Contact Name, Title, Email, Phone, Assigned Rep, Enrichment Status, Send Status, Open Count, Last Opened. Enrichment Status comes from the existing enrichment-blob status already on `ContactView` (`enriched | rebranded | closed | nomatch`, blank when un-enriched); Send Status is the raw `sendStatus` value.
- [ ] Filename: `{slugified-list-name}-all-entries.csv`.
- [ ] The existing opened/not-opened segment export behaves exactly as before (same columns, same filtering, same filenames). Generalize `exportCsv` to a scope (`'all' | 'opened' | 'notOpened'`) rather than duplicating it.
- [ ] `./gates.sh` passes in the worktree (run from repo root).
- [ ] `/Users/zachburns/code/.worktrees/abs/main-list-export/.agent/SUMMARY.md` written: what changed, gate results, assumptions encountered beyond this spec, and a drafted share-with-client message. That path is the WORKTREE ROOT, spelled absolutely on purpose — a relative `.agent/` from a subdirectory lands where the orchestrator's completion watch never sees it (LYS-493).
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.
- [ ] Final step, after everything above: **commit your work to the branch**, then run `~/code/agent-workflow/phase2-kit/bin/announce-done.sh abs/main-list-export finished` (or `gates-failed` if gates are still red after your one retry). A branch with uncommitted work is not done (LYS-482). Before announcing, confirm both halves yourself: `git log --oneline` shows your commit(s), and the SUMMARY.md path above exists exactly as written.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the conservative judgment call and record it in `.agent/SUMMARY.md`.
- Follow AGENTS.md. Minimal diff: this task should touch `ListDetail.tsx` and nothing else (a small pure helper extracted alongside it is acceptable).
- Keep the export fully client-side from the already-hydrated `rows` — no new route handler, no new server action, no new dependency.
- Do NOT touch auth/middleware, Supabase migrations, or SendGrid gating. Do NOT commit anything under `**/data/`, `**/intake/`, `**/output/`, or generated mockup files (real client PII).
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop and write what you tried and the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `apps/web/app/lists/[id]/ListDetail.tsx:283-306` — the existing `exportCsv` (escape closure, Blob + synthetic anchor download). Generalize this; keep its escaping approach.
- `apps/web/app/lists/[id]/ListDetail.tsx:384-405` — the header action cluster to add the button to; match its existing button styling.

## Assumptions (made by the spec-writer — review these first)

1. "Main list page" → the list detail page `/lists/[id]`, not the lists index → the entries and existing exports live there, and both the design prompt and client mockup place Export CSV in the detail header.
2. Export scope → ALL rows, ignoring any active filter/search → capture says "the full list and status of each entry"; the segment exports already cover filtered slices.
3. "Status of each entry" → add Enrichment Status + Send Status columns to the existing column set → capture explicitly says "whether they have been enriched or not."
4. Implementation → client-side from the hydrated `rows`, no server endpoint → smallest change consistent with the existing pattern; the page already ships all rows to the client.
5. Known pre-existing limitation, accepted not fixed here: Supabase `max_rows = 1000` (supabase/config.toml) can truncate the detail page — and therefore this export — for lists over 1,000 contacts (the dashboard fetch was paginated for this in the base commit; the detail fetch may still be capped). That truncation exists today for the whole page, not just the export. Flagged for a follow-up issue rather than expanding this task's scope.
