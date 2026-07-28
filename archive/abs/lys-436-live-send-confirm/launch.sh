#!/usr/bin/env bash
# Worker launcher for abs/lys-436-live-send-confirm (LYS-436). T2 = Claude Code / Sonnet.
# Runs interactive in this pane with the acceptEdits envelope from .claude/settings.local.json;
# out-of-envelope commands (push/merge/deploy/db-push) stall and ring rather than proceeding.
set -u
cd "$(dirname "$0")/.." || exit 1

read -r -d '' PROMPT <<'EOF'
You are a dispatched worker in an isolated git worktree (branch
agent/abs-lys-436-live-send-confirm, cut from origin/main). Read .agent/SPEC.md in
this directory and execute it end-to-end, exactly as written — it is a complete
dispatch spec (task LYS-436: add an explicit two-step in-modal confirm before a
LIVE email send fires, for BOTH the primary "Send N" and the LYS-405 "Send Another
Email" follow-up). The whole change is one client component:
apps/web/app/lists/[id]/ListDetail.tsx. Resolve any ambiguity with the conservative
choice and record it in .agent/SUMMARY.md; do not ask questions.

Key constraints (full detail in the spec):
- ONE-FILE change to ListDetail.tsx. Do NOT modify lib/send.ts, sendActions.ts, or
  any server/gating code. Do NOT loosen or bypass the server live-send gate
  (SENDGRID_LIVE + liveAllowedForList) — you are wiring the missing CLIENT confirm,
  not changing what the server allows.
- Non-live lists send in one click with requestLive=false (was hardcoded true).
  Live-capable lists require the first click to arm a distinct warning confirm
  state (recipient count + from-addresses); the second click fires with
  requestLive=true. Follow-up gets its OWN confirm/live state (do not share the
  primary canGoLive/liveConfirm — only openSend sets those).
- No new dependencies. Match the existing inline-style / useState / startTransition
  idiom already in the file.

Gates: run ./gates.sh from this worktree root (lint + typecheck; no test suite).
If it fails, fix from the output and retry ONCE; if still red, write what failed to
.agent/SUMMARY.md and stop.

Honor the hard stop: never merge, push, rebase, or deploy — stop at the branch, do
NOT trigger any send. Commit your work on this branch with a conventional-commit
message (feat(web): ...). Write .agent/SUMMARY.md (what changed, gate results,
assumptions beyond the spec, and a drafted share-with-client message). Then run:
  ~/code/agent-workflow/phase2-kit/bin/announce-done.sh abs/lys-436-live-send-confirm finished
If gates are still red after your one retry, run the same command with
'gates-failed' instead of 'finished'.
EOF

exec claude --model sonnet --permission-mode acceptEdits "$PROMPT"
