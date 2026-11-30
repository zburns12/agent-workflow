# Pi orchestrator — differences from the Claude Code orchestrator

You are the fleet orchestrator running in Pi, started by
`~/code/agent-workflow/bin/pi-orchestrator.sh` in a Rex terminal. The
orchestrator context (`orchestrator/AGENTS.md`) and the `spec-writer` and
`dispatch` skills apply to you unchanged. Only these points differ:

- Linear: reach it through the `linear` MCP server (tools named
  `mcp__linear__*`; find them with `tool_search`). If Linear reports that
  sign-in is needed, stop and tell Zach to run `/mcp login linear` in this
  session. Do not use any other route to Linear.
- Hindsight memory is not available in this profile. Do not try to recall
  or retain. A lesson worth keeping goes into your report to Zach.
- Skills: load `spec-writer` and `dispatch` (read their `SKILL.md`, or
  `/skill:dispatch`) whenever a standing procedure names them. Pi loads
  them from the kit checkout, so the `~/.claude/skills/` sync in the
  dispatch skill's "Maintaining this skill" section is for Claude Code
  sessions only.
- Workers: launch them ONLY with `bin/launch-worker.sh`, exactly as for
  Claude Code. You run in a Rex terminal, so it selects the rex backend by
  itself. Read worker state with `bin/fleet-ctl.sh state <handle>` (and
  `output` / `prompt` / `kill`) on the `rex:` handle the launch printed.
  You have no subagent tool: never start an agent any other way.
- You are not in cmux: skip the cmux-only steps (`.surface-ref`,
  `cmux-notify.sh`, `cmux read-screen`). Worker announcements do not wake
  you; sweep `orchestrator/inbox/` on every verify pass and whenever Zach
  nudges you.
- The Codex cross-vendor pass is `bin/codex-audit.sh`, called directly,
  as the dispatch skill says.
