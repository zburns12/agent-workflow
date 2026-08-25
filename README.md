# agent-workflow — Fleet Machinery

Everything for Zach's agentic development system: per-repo agent standards
(formerly phase 1), and the dispatch/intake fleet machinery (formerly
phase 2). Kit directories were promoted to the repo root in the 2026-08
restructure; the old `phase1-kit/` and `phase2-kit/` paths are gone.

## Layout

- `orchestrator/` — the orchestrator's home and cmux workspace directory:
  `CLAUDE.md` (role, client → repo → workspace mapping, routing rubric,
  standing procedures) and `linear-intake.md` (queue conventions, phone
  capture recipe)
- `skills/spec-writer/` — SKILL.md + spec-template.md: raw capture →
  one-shot spec with assumptions list
- `skills/dispatch/` — SKILL.md: dispatch, verify, and close-out procedures
- `bin/` — deterministic scripts: `dispatch.sh` (worktree creation),
  `closeout.sh` (worktree/branch teardown), `announce-done.sh` (worker →
  orchestrator hand-off), `codex-audit.sh` (cross-vendor review pass;
  verdict schema in `codex-audit.schema.json`)
- `ci/agent-ci.yml` — CI for agent-written branches; install at
  `.github/workflows/agent-ci.yml` per repo, trimmed per tier
- `templates/` — per-repo bootstrap artifacts: `AGENTS.md.template`
  (canonical context file with tier tag) and `gates.sh.template`
  (deterministic quality gates)
- `claude-hooks-settings.json` — hooks block to merge into
  `~/.claude/settings.json`; bridges agent lifecycle events → cmux
  notifications via `~/.claude/hooks/cmux-notify.sh`
- `worker-permissions.settings.json` — worker permission envelope; commit
  a repo-specific copy at `.claude/settings.json` in each repo
- `t3/` — T3 Code control-plane machinery (Phase 0 of
  `patches/t3-control-plane-migration.md`): `t3.env` (pinned t3 version,
  shim pin, tier → provider/model pins — the single source of truth for
  pins per §7.4), `ws-client.mjs` (direct WS client speaking the T3
  contracts; the dispatch transport), `clients.map` (client → repo_root,
  mirrors orchestrator/CLAUDE.md)
- `bin/launch-worker.sh` — v2, the only permitted worker launch path;
  control plane selected by `FLEET_CONTROL_PLANE=cmux|t3` (default cmux).
  `bin/t3-serve.sh` runs the pinned T3 server with the §7 posture;
  `bin/t3-smoke.sh` is the repeatable zero-provider-cost smoke test
- `patches/` — small patches worth keeping alongside the machinery
- `archive/` — completed task artifacts (specs, summaries) and
  `phase1-bootstrap.md`, the historical one-shot bootstrap spec

## One-time machine setup

1. Install the notification bridge user-wide:

   ```
   mkdir -p ~/.claude/hooks
   cp .claude/hooks/cmux-notify.sh ~/.claude/hooks/
   chmod +x ~/.claude/hooks/cmux-notify.sh
   ```

2. Merge the `hooks` block from `claude-hooks-settings.json` into
   `~/.claude/settings.json` (merge arrays if you already have hooks).
   Restart Claude Code and confirm a trivial task rings the cmux pane
   green on stop.

3. pi → cmux integration: install the cmux extension from the pi-tools
   ecosystem (joelhooks/pi-cmux) rather than hand-rolling hooks.

4. Pair the cmux iOS companion so milestone notifications reach your phone.

5. Install the skills where Claude Code finds them (repo copies are the
   source of truth; re-sync after ANY edit — see "Maintaining this skill"
   in `skills/dispatch/SKILL.md`):

   ```
   rsync -a --delete ~/code/agent-workflow/skills/dispatch/ ~/.claude/skills/dispatch/
   rsync -a --delete ~/code/agent-workflow/skills/spec-writer/ ~/.claude/skills/spec-writer/
   ```

6. Create the stable cmux workspaces: `orchestrator` (directory:
   `~/code/agent-workflow/orchestrator`), plus one per client/product from
   the mapping table in `orchestrator/CLAUDE.md`. Launch Claude Code on
   Opus in the orchestrator workspace and leave it running.

7. Linear: do the 5-minute label setup in `orchestrator/linear-intake.md`.

## Per-repo bootstrap

Every active repo needs: `AGENTS.md` with a tier tag (from
`templates/AGENTS.md.template`), `CLAUDE.md` as a symlink to it, a working
`gates.sh` (from `templates/gates.sh.template`), and — for Tier A/B — a
committed `.claude/settings.json` worker envelope generated from
`worker-permissions.settings.json` with the repo's actual gate commands.
Tier-C repos get bootstrapped lazily, the next time you touch one. The
original one-shot bootstrap spec is archived at
`archive/phase1-bootstrap.md`. A repo where the gates trial run fails on
main is pre-existing debt, not the bootstrap's doing.

## Running the pipe

Capture tasks as Linear issues (label `agent-intake`), then tell the
orchestrator "check intake". It writes the spec (spec-writer skill), posts
assumptions to the issue, cuts the worktree (`bin/dispatch.sh`), launches
the worker in an ephemeral workspace, verifies by reproducing gates
itself, and closes out (`bin/closeout.sh`) only after Zach approves the
diff. If any cmux step stumbles, pin the exact working command into
`skills/dispatch/SKILL.md` so every future dispatch is deterministic.

## Phase 3 (later)

Standardized cross-vendor review prompts (W3-full), the diff-digest prompt
(W3-lite), `review-level.sh` escalation triggers, and the model scorecard
tooling (the dispatch skill already appends to
`~/code/agent-workflow/scorecard.log` so data accumulates from day one).
