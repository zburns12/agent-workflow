#!/usr/bin/env bash
# Worker launcher for betterblend/outreach-fork (LYS-416). T3 = Claude Code / Opus.
# Runs interactive in this pane with the acceptEdits envelope from .claude/settings.json;
# out-of-envelope commands stall and ring rather than proceeding silently.
set -u
cd "$(dirname "$0")/.." || exit 1

read -r -d '' PROMPT <<'EOF'
You are a dispatched worker in an isolated git worktree. Read .agent/SPEC.md in
this directory and execute it end-to-end, exactly as written — it is a complete
dispatch spec (task LYS-416: subtree-fork outreach-saas into the BB monorepo's
apps/outreach and stand it up gates-green; NOT the schema re-spine or auth
re-parent). Resolve any ambiguity with the conservative choice and record it in
.agent/SUMMARY.md; do not ask questions. Honor the hard stop: never merge, push,
rebase, or deploy — stop at the branch. When you have written .agent/SUMMARY.md
and gates are green, run:
  ~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/outreach-fork finished
If gates are still red after your one retry, write what failed to
.agent/SUMMARY.md and run the same command with 'gates-failed' instead of
'finished'.
EOF

exec claude --model opus --permission-mode acceptEdits "$PROMPT"
