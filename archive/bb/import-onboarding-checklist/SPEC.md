# Spec: Better Blend / import-onboarding-checklist

- Linear issue: https://linear.app/lysten/issue/LYS-378/add-checklist-with-automation-triggers
- Repo: `~/code/betterblend/platform` · module: `apps/launch` (the "Launch" store-opener tool) · tier: **A**
- Routing: clarity=med · blast=high · failure-cost=med → **T3** (Opus via Claude Code) + Forge/Codex audit
- Branch: `agent/bb-import-onboarding-checklist`

## Task

Get Better Blend's real master store-opening checklist **into the Launch tool** as
structured, viewable content, and make it look right — this is Phase 1 of LYS-378.
The client sent their live "New Store Onboarding Timeline Checklist" (the .docx
attached to the Linear issue; plaintext + raw XML also saved at
`~/code/agent-workflow/orchestrator/scratchpad/` mirror →
`/private/tmp/claude-501/-Users-zachburns-code-agent-workflow-orchestrator/43a90670-1996-4978-b8eb-2b07df2fa580/scratchpad/checklist_x/word/document.xml`).

The Launch app already has a checklists feature (`checklists` → `checklist_items`,
assignable to locations with per-item completion). But its item model is **flat** —
a checklist is a name + a single ordered list of `label`-only items. The client's
document is **hierarchical and richer**:

- **5 phases** (PHASE 1 Business Setup / Site Selection / Lease Signing; PHASE 2
  Layout Development / Contractor Bidding / Permitting; Phase 3 Grand Opening
  Timeline / Vendor Setup / Training / Hiring; Phase 4 Final Inspections + Store
  Setup; Phase 5 Final Walkthrough / Team Training / Grand Opening).
- Each phase has **top-level steps**, and each step is **owned by a persona**
  (the color legend at the top of the doc: Macy, Isaac, Kim, Logan, Corbin/CBRE,
  HQ Team, Franchisee).
- Each step has **nested detail sub-bullets** (the specifics of what that owner does).

Faithfully representing that — phase grouping, a per-step owner badge, and the
detail text — **is** what "make sure it looks okay" means for this artifact;
flattening it to ~60 unlabeled checkbox rows would not be acceptable. So Phase 1 =
(a) extend the item model additively to carry phase / owner / detail, (b) seed the
client's real checklist from the .docx, and (c) render it grouped-by-phase with
owner color badges + detail, in both the checklist editor and the store-detail view,
preserving the existing assign / toggle / progress behavior.

**Explicit non-goals (deferred to Phase 2 of this ticket — do NOT build):** the
automated email-trigger system, the persona→email-address mapping, any actual email
sending, and any new CRUD UI for editing phase/owner/detail on items. Zach's ticket
is explicit: "To start, I would like to just get the checklist into the tool, make
sure it looks okay, and then we can work on how to do the automated trigger piece."

## Definition of done

- [ ] **Additive migration** (`supabase/migrations/<new-timestamp>_extend_checklist_items.sql`)
      adds **nullable** columns `phase text`, `owner text`, `detail text` to
      `checklist_items`. Nullable = backward compatible with existing seed items and
      the existing `addChecklistItem` action (which sets none of them). Do not alter
      or drop any existing column.
- [ ] **Seed migration** inserts a new checklist **"New Store Onboarding Checklist"**
      whose items reconstruct the .docx: `label` = the step header, `owner` = the
      persona (see owner keys below), `detail` = the step's nested sub-bullets joined,
      `phase` = the phase heading, `position` = global order preserved across phases.
      Fold this into a redefined `reset_launch_demo()` (the single source of truth that
      migration 4 established and re-runs) so "Reset demo data" keeps the checklist —
      follow that migration's exact pattern, and `select reset_launch_demo();` at the end.
      Assign the new checklist to the in-development demo stores so the grouped store-
      detail rendering is visibly exercised (a few sample completions on one is fine).
- [ ] **Persona legend** as a hard-coded constant (Zach: "those can be hard-coded") in
      `src/lib/checklists.ts` (or `src/lib/personas.ts`): the 7 personas → an on-dark
      chip color. Adapt the doc's white-background colors to legible on-dark chips the
      way `theme.ts` `STAGE_STYLE` does — do **not** use the raw Word colors. Canonical
      owner keys (match these exactly in the seed): `Macy`, `Isaac`, `Kim`, `Logan`,
      `Corbin/CBRE`, `HQ`, `Franchisee`.
- [ ] **Types + fetches:** extend `ChecklistItem` and `AssignedChecklistItem` (and the
      editor/store-detail row shapes) with `phase`/`owner`/`detail`; add the columns to
      the `select(...)` in `checklists/[id]/page.tsx` and wherever the store-detail
      page loads assigned items. Add a `groupByPhase(items)` helper in `lib/checklists.ts`.
- [ ] **Rendering:** in the checklist editor (`ChecklistEditorClient` items panel) and
      the store-detail view (`LocationChecklists`), render items **grouped under phase
      section headers**, each item showing an **owner color badge** and its **detail**
      text (secondary/muted). Preserve assign, toggle-complete, and progress behavior
      unchanged. Show the persona legend once at the top of the checklist view. Items
      with null phase/owner (e.g. future manually-added ones) must still render fine
      (ungrouped "Other" section / no badge) — don't crash on nulls.
- [ ] `./gates.sh` passes in the worktree (run from **repo root** `~/code/betterblend/platform`).
- [ ] **Visual check (this is the acceptance bar):** apply the migration to local
      Supabase (`pnpm --filter @betterblend/launch db:reset`), run
      `pnpm --filter @betterblend/launch dev`, and capture screenshots of (1) the new
      checklist in the editor and (2) a store-detail page showing it grouped with owner
      badges. Put the screenshots + notes in `.agent/SUMMARY.md`.
- [ ] `.agent/SUMMARY.md` written: what changed, gate results, **screenshots**, every
      assumption encountered beyond this spec, and a **drafted share-with-client message**
      (Tier-A) summarizing "your checklist is now in the tool, here's how it looks,
      automated triggers are the next step."
- [ ] **STOP at the branch + local preview. Do not merge, push to main, or deploy.**

## Constraints

- Complete in a single pass; do not ask clarifying questions — make the conservative
  call and record it in `.agent/SUMMARY.md`.
- Follow `AGENTS.md`. **Minimal diff** — touch nothing unrelated.
- **Reconstruct the hierarchy from the .docx structure, not from eyeballing flattened
  text.** Parse `document.xml`: use list indent levels (`w:ilvl`/`w:numId`) and bold
  runs to separate step headers from detail sub-bullets, and use the run **font colors**
  correlated against the legend (Macy=Green, Isaac=Blue, Kim=Purple, Logan=Teal,
  Corbin/CBRE=Red, HQ=Orange, Franchisee=Black) to assign `owner`. Where a step's color
  is ambiguous, fall back to the leading actor name ("Macy to…" → `Macy`); where still
  ambiguous, leave `owner` null. This parse is a one-time authoring step to produce the
  seed SQL — **the running app needs no docx-parsing dependency.**
- Use `createServiceClient` from `@/lib/supabase/server` for all DB access — never
  instantiate a Supabase client directly (AGENTS.md).
- Do **not** add a test runner or test files (AGENTS.md — deliberate gap).
- Do **not** add new runtime dependencies. If parsing the docx locally needs a tool,
  do it outside the app (scratch script / one-off) so no dep lands in `apps/launch`.
  If any dependency addition becomes unavoidable, flag it prominently in the summary.
- Schema change is in-scope **because the task explicitly asks to get this data into the
  tool** — but keep it additive; do not touch auth/session/payment/RLS or migrate any
  existing rows. New columns inherit the table's existing permissive RLS.
- New migration must follow the existing timestamped filename convention and be additive.
- If gates fail: fix from the output, retry **once**. If still failing, stop and write
  what you tried + the remaining failure to `.agent/SUMMARY.md`.

## Canonical examples

- `apps/launch/supabase/migrations/20260605000004_create_checklists.sql` — the
  migration + seed + `reset_launch_demo()` single-source pattern to imitate for both
  the column-add and the seed. Note how it redefines `reset_launch_demo()` and calls it.
- `apps/launch/src/lib/checklists.ts` — the types to extend and where `groupByPhase` goes.
- `apps/launch/src/app/(app)/checklists/[id]/ChecklistEditorClient.tsx` (`ItemsPanel`/
  `ItemRow`) + `checklists/[id]/page.tsx` — editor render + the `select(...)` to widen.
- `apps/launch/src/app/(app)/launch/[id]/LocationChecklists.tsx` — store-detail render +
  toggle/progress to preserve; add phase grouping + owner badge here too.
- `apps/launch/src/lib/theme.ts` `STAGE_STYLE` — the pattern for on-dark colored badges;
  imitate it for the persona legend chip colors.

## Assumptions (made by the spec-writer — review these first)

1. **Scope = Phase 1 only** (import + display), automation triggers deferred → because
   the ticket says so verbatim. If you wanted triggers in this pass, reopen with that scope.
2. **Model faithfully rather than flatten** → chose an additive `phase`/`owner`/`detail`
   extension of `checklist_items` over dumping ~60 flat rows, because "make sure it looks
   okay" for *this* document means preserving its phase/owner/detail structure. Rejected a
   full new sections/sub-tasks table set as over-engineering for Phase 1 (reversible: can
   normalize later).
3. **Personas hard-coded in code, not a DB table** → because Zach said "those can be
   hard-coded," and a static legend is the smallest reversible choice. When Phase 2 needs
   persona→email, this constant is the seam to grow into a table.
4. **Owner derived from doc color-coding, then leading-actor fallback, else null** → the
   doc encodes ownership by text color, not a structured field; null renders with no badge.
5. **Detail sub-bullets stored as joined `detail` text on the step item**, not as separate
   child rows → keeps the existing flat-completion + progress model intact (progress still
   counts top-level steps). A sub-task table is Phase-2 territory if the client wants to
   check off sub-items.
6. **Editor gets read/display of the new fields, not editing UI for them** → adding
   phase/owner pickers to the add-item flow is scope the capture didn't ask for; deferred.
   Existing add-item continues to create null-field items (must render gracefully).
7. **Seed the new checklist into `reset_launch_demo()` and assign it to in-dev demo
   stores** → so the store-detail rendering is actually visible for the "looks okay" check;
   the reset function is the established single source of truth, so the checklist must live
   there or a demo reset would delete it.
8. **On-dark adapted chip colors, not raw Word colors** → the Word legend colors are tuned
   for white paper; Launch is a dark "Botanical Executive" theme, so chips follow the
   `STAGE_STYLE` on-dark approach for legibility.
9. **`client-slug = bb`, `task-slug = import-onboarding-checklist`** for branch/worktree.
