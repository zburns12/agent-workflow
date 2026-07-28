#!/usr/bin/env bash
# Worker launcher for betterblend/library-app-migration (LYS-426). T3 = Claude Code / Opus.
set -u
cd "$(dirname "$0")/.." || exit 1

read -r -d '' PROMPT <<'EOF'
You are a dispatched worker in an isolated git worktree. Read .agent/SPEC.md and
execute it end-to-end, exactly as written (LYS-426 / Phase 4 of LYS-421): repoint
apps/hub off franchise-hub onto the betterblend-platform project, make the Library
data client library-schema-aware while spine tables + RPCs go through a public
client, delete the /auth/bridge two-project flow, and fix realtime to the library
schema. This is a PURE CODE change: you have NO database or cloud credentials and
must not run supabase/psql/curl against anything. The #1 risk is mis-routing a
.from()/.rpc() to the wrong schema client (compiles clean, fails at runtime) — audit
every call site. Resolve ambiguity conservatively and record it in .agent/SUMMARY.md;
do not ask questions. Honor the hard stop: never merge, push, rebase, or deploy —
stop at the branch. Leave the platform service-role key as a documented placeholder;
do not invent one. When .agent/SUMMARY.md is written and ./gates.sh is green from the
repo root, run:
  ~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/library-app-migration finished
If gates are still red after one retry, write what failed to .agent/SUMMARY.md and run
the same command with 'gates-failed' instead of 'finished'.
EOF

exec claude --model opus --permission-mode acceptEdits "$PROMPT"
