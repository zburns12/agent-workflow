# Phase 1 Kit — Consolidate

Everything needed for Phase 1 of the architecture doc. One-time setup on
your machine, then a repeatable per-repo bootstrap that Claude Code runs.

## Contents

- `AGENTS.md.template` — canonical per-repo context file, with tier tag
- `gates.sh.template` — per-repo deterministic quality gates
- `.claude/hooks/cmux-notify.sh` — bridges agent lifecycle events → cmux notifications
- `claude-hooks-settings.json` — hooks block for `~/.claude/settings.json`
- `phase1-bootstrap.md` — the one-shot spec Claude Code runs per repo

## One-time machine setup (you, ~10 minutes)

1. Unpack this kit somewhere stable, e.g. `~/code/agent-workflow/phase1-kit/`
   (the bootstrap spec references that path — adjust it if you use another).

2. Install the notification bridge user-wide:

   ```
   mkdir -p ~/.claude/hooks
   cp .claude/hooks/cmux-notify.sh ~/.claude/hooks/
   chmod +x ~/.claude/hooks/cmux-notify.sh
   ```

3. Merge the `hooks` block from `claude-hooks-settings.json` into
   `~/.claude/settings.json` (create the file if it doesn't exist; if you
   already have hooks, merge the arrays rather than replacing). Restart
   Claude Code, then sanity-check inside cmux: run a trivial Claude Code
   task and confirm the pane gets a green notification ring when it stops.
   If not, run `cmux notify --help` and align the flags in cmux-notify.sh —
   cmux is young and its CLI may drift.

4. pi → cmux integration: install the cmux extension from the pi-tools
   ecosystem (joelhooks/pi-cmux) rather than hand-rolling hooks — it
   already handles sidebar status, lifecycle notifications, and tool
   activity display for pi sessions.

5. Pair the cmux iOS companion so milestone notifications reach your phone.

## Per-repo bootstrap (Claude Code, repeat per active repo)

Start with the two Tier-A apps and the internal tools — not all 20 repos.
Tier-C repos get bootstrapped lazily, the next time you actually touch one.

For each repo: open `phase1-bootstrap.md`, set the tier line, then run it
as a one-shot from the repo root:

```
cd ~/code/some-repo
claude "$(cat ~/code/agent-workflow/phase1-kit/phase1-bootstrap.md)"
```

Review the `chore/phase1-agent-standard` branch it produces (the diff is
just docs + one script — a fast skim), merge, done. Sonnet is fine for
this task; it's well-specified with a template to follow. A repo where the
gates trial run fails on main is worth noting — that's pre-existing debt,
not the bootstrap's doing.

## Definition of done for Phase 1

Every active repo has: AGENTS.md with a tier tag, CLAUDE.md as a symlink,
a working gates.sh. Your machine has: cmux notification hooks firing for
Claude Code and pi, iOS companion paired, no minion.sh anywhere.
