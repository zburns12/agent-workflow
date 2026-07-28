# Phase 2 Kit — Dispatch + Intake

The fleet machinery and its front door. Prerequisites: Phase 1 complete
(AGENTS.md + tiers + gates.sh in active repos, pi-cmux installed, Linear
MCP wired into Claude Code and pi).

## Contents

- `orchestrator/CLAUDE.md` — the orchestrator's context: role, client/
  product → repo → workspace mapping, condensed routing rubric, standing
  procedures, conventions
- `skills/spec-writer/` — SKILL.md + spec-template.md: raw capture →
  one-shot spec with assumptions list
- `skills/dispatch/` — SKILL.md: dispatch, verify, and close-out procedures
- `bin/dispatch.sh` — deterministic worktree creation
- `bin/closeout.sh` — deterministic worktree/branch teardown
- `linear-intake.md` — queue conventions and your phone capture recipe

## Install (~15 minutes)

1. Unpack to `~/code/agent-workflow/phase2-kit/` (paths in the skills
   assume this). `chmod +x bin/*.sh`.

2. Create the orchestrator's home:
   ```
   mkdir -p ~/code/agent-workflow/orchestrator
   cp orchestrator/CLAUDE.md orchestrator/linear-intake.md ~/code/agent-workflow/orchestrator/
   ```
   Review the mapping table in that file — correct anything before first
   run; the orchestrator treats it as ground truth.

3. Install the skills where Claude Code finds them:
   ```
   mkdir -p ~/.claude/skills
   cp -r skills/spec-writer skills/dispatch ~/.claude/skills/
   ```

4. Create the stable cmux workspaces if you haven't: `orchestrator`
   (directory: ~/code/agent-workflow/orchestrator), plus one per client/
   product from the mapping table. Launch Claude Code on Opus in the
   orchestrator workspace and leave it running.

5. Linear: do the 5-minute label setup in `linear-intake.md`.

## First run — do this deliberately, at your desk

Pick a real but small task (Tier B is ideal). Then:

1. Capture it as a Linear issue per the recipe — yes, even at your desk;
   you're testing the pipe, not the task.
2. Tell the orchestrator: "check intake." Watch it query Linear, write the
   spec, post the assumptions comment, cut the worktree, open the
   ephemeral workspace, and launch the worker.
3. Let the worker finish. Confirm the orchestrator reproduces gates and
   the green ring fires.
4. Review the diff and the assumptions list. Approve. Watch close-out:
   worktree gone, workspace closed, issue Done.

If any cmux step stumbles (workspace creation, pane launch), the fix goes
in `skills/dispatch/SKILL.md` — it's written to check `cmux --help`
before guessing, but pin the exact working commands into the skill once
you know them so every future dispatch is deterministic.

Run 2–3 more at the desk before trusting a from-the-phone dispatch. The
Lysten checklist task is a fine candidate for the first real W5 run once
the pipe is proven.

## What Phase 3 adds later

Standardized Codex review prompts (W3-full), the diff-digest prompt
(W3-lite), `review-level.sh` escalation triggers, and the model scorecard
tooling (the dispatch skill already appends to
`~/code/agent-workflow/scorecard.log` so data accumulates from day one).
