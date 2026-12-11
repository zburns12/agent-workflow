# Patch: Pi orchestrator on Rex (LYS-750, Phase A)

**Status:** Phase A, the committed part, written 2026-11-29 on branch `agent/fleet-pi-orchestrator`. The live part (§7) is checked by the orchestrator on Zach's Mac after merge-readiness.
**Scope:** Adds Pi as a **second, alternative** orchestrator. It runs in a Rex terminal and uses the same context, skills and scripts as the Claude Code orchestrator. Pi orchestrates only. Workers stay `claude` / `codex`, launched by `bin/launch-worker.sh` through the Rex driver.
**Non-goals:** copied from the issue in §10. They are binding.
**2026-12-11:** the herdr backend was removed from the kit (LYS-808); herdr mentions below are history.
**Update 2026-12-11 (LYS-791):** the Linear MCP server is gone from the Pi profile (`pi/orchestrator/mcp.json` is `{"mcpServers": {}}`). Pi reads Linear only through `bin/fleet-intake.sh` (internal-class issues only; the launcher exports `FLEET_ORCHESTRATOR=pi` and refuses to start when the `pi` row of `routing/orchestrators.tsv` does not match its model and key) and writes only through `bin/fleet-linear.sh --harness pi`. The `linear` MCP text below (§0, §3 decisions, §6 sign-in) is history. An agent dir that still holds `mcp-auth.json` gets one launcher line asking Zach to delete it.

---

## 0. Summary

The Claude Code orchestrator (`orchestrator/`, its context file, `skills/spec-writer`, `skills/dispatch`) keeps working exactly as before. The orchestrator context moves from `orchestrator/CLAUDE.md` to `orchestrator/AGENTS.md`. Pi reads `AGENTS.md` directly. Claude Code reads it through a one-line `@AGENTS.md` import that is now the whole of `CLAUDE.md`. A new launcher, `bin/pi-orchestrator.sh`, starts Pi with:

- a dedicated agent dir, materialized from the committed profile in `pi/orchestrator/`;
- the pinned model `openrouter/google/gemini-4-carbon`;
- the two kit skills, loaded by path;
- the built-in `linear` MCP server;
- a short Pi-only appendix.

Nothing global is installed or edited. Rollback is to stop using the launcher and delete one directory.

**Invariant preserved:** a dispatch from Pi is byte-for-byte the same `launch-worker.sh` call the Claude Code orchestrator makes. Gates, the Codex cross-vendor pass, the denial protocol, the hard stop and close-out-after-approval are the same text in the same file.

---

## 1. What changes and why

| Piece | Change | Why |
|---|---|---|
| `orchestrator/CLAUDE.md` | Content moved to `orchestrator/AGENTS.md`; `CLAUDE.md` is now `@AGENTS.md` | One source of truth that both harnesses read. Pi and Codex read `AGENTS.md`; Claude Code follows `@` imports. |
| `orchestrator/AGENTS.md` | New. Same text, except the opening paragraph | That sentence ("You run as a long-lived Claude Code session") was false for Pi. Nothing else changed (§5, SUMMARY diff). |
| `pi/orchestrator/` | New profile source: `settings.json`, `mcp.json`, `APPEND_SYSTEM.md` | A reproducible Pi profile from the repo. No secrets, and no absolute paths that are not derived at launch. |
| `bin/pi-orchestrator.sh` | New launcher | One entry point that makes the isolation guarantees, has a side-effect-free `--plan`, and is covered by the selftest. |
| `skills/*/SKILL.md` | Frontmatter added (`name`, `description`), body unchanged | Hard blocker: Pi 1.7.0 does not load a `SKILL.md` without a `description`, even one passed with `--skill` (verified with Pi's own `loadSkills`, §4.5). Claude Code reads the same frontmatter. |
| `bin/fleet-selftest.sh` | New section 19 (7 checks) | Proves the launcher's guarantees with a fake `pi` and a fake `security`. |
| `README.md`, `t3/clients.map`, `grokbot/workflow.yaml` | `orchestrator/CLAUDE.md` → `orchestrator/AGENTS.md`; README gains a Pi section | These files named the old source-of-truth path. |

## 2. What stays

- `bin/launch-worker.sh`, `bin/dispatch.sh`, `bin/closeout.sh`, `bin/announce-done.sh`, `bin/codex-audit.sh`, `bin/fleet-ctl.sh` and every file in `drivers/` are byte-identical to the base.
- The tier → model map (`t3/t3.env`, `drivers/*.env`) and the routing rubric.
- The Claude Code orchestrator: same cwd, same content (through the import), same `~/.claude/skills/` sync.
- The global Pi profile `~/.pi/agent`. It is not read for config and not written.
- Worker dispatch. Pi never dispatches a Pi worker.

## 3. Profile layout

Committed source (`pi/orchestrator/`):

```
pi/orchestrator/
├── settings.json      # openrouter / google/gemini-4-carbon, thinking high, compaction + retry
│                      # (as global), packages: @FLEET_PI_EXTENSIONS@/reviewStages,
│                      # @FLEET_PI_EXTENSIONS@/lysten-guardrails; no extra extensions or skills
├── mcp.json           # mcpServers.linear = https://mcp.linear.app/mcp, exposure "deferred"
└── APPEND_SYSTEM.md   # the Pi-only differences (Linear, no Hindsight, rex: handles, no cmux)
```

Materialized agent dir, `${FLEET_PI_HOME:-~/.local/state/fleet-pi-orchestrator}`, outside the repo and outside `~/.pi`:

```
settings.json     # rewritten from the source on EVERY launch (@FLEET_PI_EXTENSIONS@ → path)
mcp.json          # copied from the source on EVERY launch
auth.json         # Pi's; never written by the launcher (empty: the key comes in by env)
mcp-auth.json     # Linear OAuth tokens (Pi built-in MCP); never touched by the launcher
mcp.log, models-store.json, sessions/ …   # Pi's own state
```

Both files are written atomically (temp file + `mv`). A `git pull` takes effect on the next launch, and auth survives because the launcher writes only those two files. Pi writes a few bookkeeping keys into `settings.json`, such as `lastChangelogVersion`. They are lost on the next launch. That is harmless: with the key absent, Pi records the version and shows no changelog (`interactive-mode.js`, `getChangelogForDisplay`). Exposure or enable changes made in `/mcp` are saved to `mcp.json` and are also reset on the next launch. To keep one, change `pi/orchestrator/mcp.json`.

How Pi is started (`--plan` prints the `pi` argv). The environment is prepared in the launcher's own shell, and then the shell `exec`s Pi directly. No `env VAR=…` wrapper is used, so the key is never an argument of any process (FOLLOWUP-1, finding 1):

```
unset PI_CMUX_* CMUX_* PI_CODING_AGENT_SESSION_DIR      # those that are set
unset OPENROUTER_API_KEY GH_TOKEN GITHUB_TOKEN LINEAR_API_KEY SSH_AUTH_SOCK …   # inherited credentials, names printed (LYS-787)
export PI_CODING_AGENT_DIR=<agent-dir> OPENROUTER_API_KEY=<value of keychain item fleet-openrouter-key>
cd <kit>/orchestrator
exec pi --agent-dir <agent-dir> --provider openrouter --model google/gemini-4-carbon \
     --no-skills --skill <kit>/skills/spec-writer --skill <kit>/skills/dispatch \
     --append-system-prompt <kit>/pi/orchestrator/APPEND_SYSTEM.md [extra args after --]
```

### Decisions

- **Agent dir = `FLEET_PI_HOME`, default `~/.local/state/fleet-pi-orchestrator`**: the same `~/.local/state/fleet-*` family as `fleet-rex`, outside the repo and `~/.pi`, and deleting it is the whole rollback.
- **Built-in MCP, not `pi-mcp-adapter`**: built-in reads `<agent-dir>/mcp.json` and keeps OAuth in `<agent-dir>/mcp-auth.json` with nothing to install. The adapter is a git package that would need a `pi install` clone into the profile, and its flags (`--mcp-config`) do not exist without it.
- **`linear` exposure `deferred`**: every Linear write (comment, state move) is a single direct tool call in the transcript, found through `tool_search`, not hidden inside a codemode script.
- **`reviewStages` and `lysten-guardrails` by path** (`FLEET_PI_EXTENSIONS`, default `~/code/pi-extensions`): referenced as they are, never copied or modified. The launcher refuses to start if either is missing, so the orchestrator never runs without its guardrails.
- **Excluded `pi-hindsight-memory`, `pi-cmux`**: required by the issue. `pi-cmux` would also carry a worker identity into the orchestrator.
- **Excluded `pi-subagents`**: the orchestrator starts workers only through `bin/launch-worker.sh`, and a subagent tool would be a second launch path.
- **`--no-skills` + two explicit `--skill`**: `~/.agents/skills/` on this Mac holds unrelated skills (cmux …) that Pi would otherwise discover. With this flag the orchestrator has exactly the kit's two skills. `reviewStages`' own `review` skill is therefore not loaded. Its `/review` extension command still is.
- **Pi appendix via `--append-system-prompt`, not in `AGENTS.md`**: Claude Code never sees Pi-only text, and the shared file stays harness-neutral.
- **Model passed as `--provider openrouter --model google/gemini-4-carbon`**: the id itself contains a `/`, so naming the provider separately avoids ambiguous parsing. The id is in Pi 1.7.0's offline catalog (`pi --offline --list-models carbon`).
- **Keychain only, one table (LYS-787)**: the launcher's `CREDENTIALS` table has one row per credential: name, the variable Pi reads, the keychain item, and `enabled` or `disabled: <reason>`. Today: `openrouter | OPENROUTER_API_KEY | fleet-openrouter-key | enabled`, and `linear-engineering | LINEAR_API_KEY | fleet-linear-engineering | disabled` (the item holds the engineering app's OAuth client secret, not an API key; Pi reaches Linear only through kit scripts, LYS-791 and LYS-796). An enabled row's value comes from its keychain item and nowhere else. A value already in the environment is never used, not even as a fallback: the launcher drops it and prints one line naming the variable. A missing or empty item refuses the launch (exit 1, one line) before anything is created. A disabled row is not read and causes no refusal. Every other credential-like variable is removed from Pi's environment and its name printed: the `bin/pi-worker.sh` list (`*_API_KEY`, `*_API_TOKEN`, `*_AUTH_TOKEN`, `*_OAUTH_TOKEN`, `*_SESSION_TOKEN`, `*_ACCESS_KEY_ID`, `*_SECRET_ACCESS_KEY`, `AWS_*`, `ANTHROPIC_*`, `OPENAI_*`, `OPENROUTER_*`, `AZURE_OPENAI_*`, `CLOUDFLARE_*`, `GOOGLE_CLOUD_*`, `GOOGLE_APPLICATION_CREDENTIALS`, `AI_GATEWAY_*`, `HF_TOKEN`, `GH_TOKEN`, `GITHUB_TOKEN`, `COPILOT_GITHUB_TOKEN`) plus `LINEAR_API_KEY`, `LINEAR_ACCESS_TOKEN` and `SSH_AUTH_SOCK` (the orchestrator does not push). No human credential reaches the orchestrator. The earlier workaround, `env -u OPENROUTER_API_KEY bin/pi-orchestrator.sh`, is no longer needed. `--plan` prints each row's item and state and the names it would ignore or remove, and reads no keychain value. Adding a credential is a row, not new logic.
- **Key by environment only**: `OPENROUTER_API_KEY` is exported in the launcher's shell, which then `exec`s Pi. The key is never written to `auth.json` and is never an argument of any process: not `pi`'s (`--api-key` is refused among the extra args) and not an `env` wrapper's. The selftest puts a recording `env` first on `PATH` to prove it.
- **Refusals compare paths by case-insensitive spelling AND by filesystem identity**: on APFS (case-insensitive by default) `~/.PI/agent` *is* `~/.pi/agent`, so a string prefix check is not containment. Every existing ancestor of the agent dir is also tested with `-ef` against `~/.pi` and the kit root. A caller `PI_CODING_AGENT_DIR` is accepted when it is the same directory under any spelling.
- **A `HOME` that is not a clean absolute path is refused**: otherwise `~/.pi` cannot be located and the containment check would compare against `/.pi`.
- **Extra args (after `--`) cannot move config or session storage**: `--agent-dir`, `--session-dir`, `--export` and `--api-key` are refused. `--session` / `--fork` are allowed only with a bare session ID (`[A-Za-z0-9][A-Za-z0-9._-]*`, not `*.jsonl`), in both `--flag value` and `--flag=value` forms. A path would read or append outside the agent dir. `--continue`, `--resume`, `--session-id <id>` and `--no-session` pass. Pi 1.7.0 has no short form for any of these flags.
- **No symlink at any depth inside an existing agent dir**: Pi would write through it, for example a `sessions -> ~/.pi/agent/sessions` link, or a single `sessions/<cwd>/s.jsonl` link that `--continue` appends to. This rule is safe because nothing installs packages into this agent dir. The two extension packages are local paths loaded in place, MCP is built in, and Pi's own downloaded tools (`bin/fd`, `bin/rg`) are regular files. If a git or npm package is ever added to `pi/orchestrator/settings.json`, Pi would clone or install it under the agent dir, and `node_modules` there carries symlinks. Then either keep it out (reference a local checkout instead) or exclude exactly that subtree from the scan in the launcher, keeping the rule for settings, auth, MCP state and sessions.
- **No dangling symlink on a protected path**: every component of `~/.pi`, the kit root, the agent dir path and a caller `PI_CODING_AGENT_DIR` must be a real directory, a symlink to an existing directory, or absent. A symlink that resolves to nothing would be read as "missing", slip past the identity checks, and have its target created by `mkdir -p`. Example: a dangling `~/.pi -> /x` with `FLEET_PI_HOME=/x/agent` writes through `~/.pi/agent`.
- **Tracing is forced off on the launcher's first line** (`set +x`): an inherited `SHELLOPTS=xtrace` or `bash -x` would otherwise print the key. Bash re-exports `SHELLOPTS` without `xtrace`, so the keychain helper and Pi do not trace either.

## 4. How each LYS-750 scope item is met

1. **Finalize `patches/pi-rex-migration.md`**: this file.
2. **Canonical orchestrator `AGENTS.md`, Claude Code compatible**: `orchestrator/AGENTS.md` holds everything. `orchestrator/CLAUDE.md` is `@AGENTS.md`, which Claude Code expands relative to the file. No procedure text is duplicated.
   - **Pi loads it exactly once.** Pi 1.7.0's `loadContextFileFromDir` returns the FIRST existing file of `AGENTS.override.md, AGENTS.md, AGENTS.MD, CLAUDE.md, CLAUDE.MD` per directory. In `orchestrator/`, `AGENTS.md` wins and `CLAUDE.md` is never read.
   - No ancestor of the kit, and not the agent dir, has a context file today. `--plan` lists every context file Pi will load, walking the same directories.
   - Verified with Pi's own `loadProjectContextFiles` (library call, no session): one file, `orchestrator/AGENTS.md`.
   - A future Claude Code that also read `AGENTS.md` would see the same text twice. That is harmless (identical content) and is not the case today.
3. **Dedicated reproducible Pi profile**: §3. `pi/orchestrator/` + the launcher reproduce the agent dir from the repo on every launch.
4. **Carbon via OpenRouter**: `settings.json` defaults plus the pinned `--provider/--model`. The key comes from the keychain item `fleet-openrouter-key` only (LYS-787; an `OPENROUTER_API_KEY` already set is ignored, see §3 "Keychain only"). A missing key is one clear error naming the `security add-generic-password` command, before Pi starts and before anything is created.
5. **spec-writer and dispatch available in Pi**: loaded by path from the kit checkout (`--skill`), so there is no copy that could drift. Both skills were read as Pi reads them:
   - **Hard blocker, fixed:** no frontmatter, so Pi dropped both (`description is required`; checked with `loadSkills` on the base files). Added `name` + `description` frontmatter, the smallest fix. Claude Code uses the same keys. The `~/.claude/skills/` sync after merge is still needed for Claude Code.
   - **Claude-Code- or cmux-only text that does not block Pi** (left as is; `APPEND_SYSTEM.md` tells Pi what to skip):
     - dispatch, "Maintaining this skill": the `~/.claude/skills/` rsync. Claude Code only; Pi reads the kit copy.
     - dispatch, cmux path, `~/.claude/hooks/cmux-notify.sh` and `.surface-ref` registration: cmux only, and the Pi orchestrator runs in Rex. Worker announcements therefore do not wake Pi; it sweeps `orchestrator/inbox/`.
     - dispatch, verify 2b, the warning not to route the audit "through a persona subagent" (`Forge`): Pi has no subagent tool. It calls `bin/codex-audit.sh` directly, which is what the skill says.
     - spec-writer, "the orchestrator context": generic, satisfied by `AGENTS.md`. `spec-template.md` is a relative path, and Pi tells the model the skill's directory.
     - "post as a Linear comment" / "move the issue": needs Linear MCP, available as `mcp__linear__*`.
6. **Linear integration**: the built-in MCP `linear` server only. OAuth state lives in `<agent-dir>/mcp-auth.json`, and the one-time login is an install step (§6). The global profile's `mcp-oauth/` is not used.
7. **Hindsight and pi-cmux excluded**: absent from `settings.json`. `--plan` lists them as `package-out`. The selftest asserts they appear in neither Pi's argv nor the materialized profile.
8. **Native Rex program status**: nothing new is built (the custom status extension is a non-goal).
   - **Workers:** the Pi orchestrator monitors them with the existing `bin/fleet-ctl.sh state|output|prompt|kill` on `rex:` handles. claude workers report `working | blocked | done | dead` through the existing OSC 7501 hooks; codex workers report `working | dead`.
   - **Pi's own session:** Pi 1.7.0 itself speaks OSC 7501 (`docs/terminal-setup.md`, "Program status"): `working`, `blocked` (an extension dialog or login), `done`, `error`, `idle`, after Rex answers its support query. So Rex shows the orchestrator's own state natively, next to the workers.
   - `drivers/rex.sh`, `drivers/rex-status.sh` and `drivers/rex-claude-settings.json` are unchanged.
9. **Worker dispatch, verification and close-out preserved**: the procedures are the same text (§5). The scripts are byte-identical (`git diff --stat origin/main -- bin drivers` shows only `bin/pi-orchestrator.sh` and `bin/fleet-selftest.sh`). The launcher passes `REX_BLOCK` / `REX_SESSION` / `REX_SERVER` through untouched, so `launch-worker.sh` run from Pi selects the rex backend by itself.
10. **Install, launch, rollback documented**: §6, §7, §9.

## 5. Acceptance criteria

| Criterion (LYS-750) | How it is met | How it is verified |
|---|---|---|
| Existing global Pi configuration remains untouched | Separate agent dir. The launcher refuses an agent dir that is or is inside `~/.pi`, checked by spelling (case-insensitive) and by `-ef` identity, so case variants and symlinks are caught. It also refuses an unclean `HOME`, a caller `PI_CODING_AGENT_DIR` naming another directory, extra args that point session storage elsewhere, and symlinks inside the agent dir. The key does not come from `~/.pi/agent/auth.json`. Known non-config touches by the referenced extensions are listed in §8. | **selftest** (sandbox `HOME/.pi` byte-identical after every case; refusals) + **live, by orchestrator** (§7 step 9) |
| Existing Claude orchestrator remains operational | `CLAUDE.md` = `@AGENTS.md`; no procedure text changed (SUMMARY diff); scripts byte-identical | **selftest** (217 base checks still pass) + **live, by orchestrator** (§7 step 10) |
| Pi can read Linear intake and produce a valid task specification | Built-in `linear` MCP; `spec-writer` loads in Pi (frontmatter fix); `AGENTS.md` procedure 1 | **live, by orchestrator** (§7 steps 4–6) |
| Pi can dispatch and monitor an existing Claude or Codex worker through Rex | `launch-worker.sh` from a Rex terminal → rex backend; `fleet-ctl.sh state` on the `rex:` handle; Rex vars pass through | **selftest** (env pass-through) + **live, by orchestrator** (§7 steps 7–8) |
| Quality gates and independent review remain mandatory | Procedures 3 and the dispatch skill's verify 2/2b unchanged word for word; `bin/codex-audit.sh` byte-identical | **selftest** (diff of `bin`/`drivers` = 2 new files) + review of the SUMMARY diff |
| Human approval and close-out procedures remain intact | Procedures 5, 6, 7 unchanged word for word | review of the SUMMARY diff |
| Existing fleet tests pass | `./gates.sh` | **selftest**: 217 → 232 checks, `gates: PASS` (231 on a case-sensitive filesystem, where the case-variant check is skipped with a printed note) |
| (spec) `--plan` side-effect free | No mkdir, no keychain, no pi, no network | **selftest** |
| (spec) missing key is one clear error | `die` naming `security add-generic-password -U -a "$USER" -s fleet-openrouter-key -w` | **selftest** |
| (spec) env scrub | `PI_CMUX_*`, every `CMUX_*`, `PI_CODING_AGENT_SESSION_DIR` removed | **selftest** |
| (LYS-787) keychain-only credentials | inherited `OPENROUTER_API_KEY` ignored, missing item refuses, stray credentials removed, disabled Linear row inert, `--plan` reads no value | **selftest** (section 27) |
| (audit) key never in any argv | export + `exec pi`, no `env VAR=…` | **selftest** (recording `env` on `PATH`) |
| (audit) refusals robust to case, unclean `HOME`, session paths, symlinks | identity + case-insensitive containment; `HOME` validated; `--session`/`--fork` path values, `--export` and `--api-key` refused; symlink scan | **selftest** (section 19b, each check run once against the unfixed 896f7d5 and seen to fail) |
| (audit 2) xtrace never prints the key; no symlink at any depth in the agent dir; no dangling symlink on `~/.pi`, the kit, the agent dir or caller paths | `set +x` first; unlimited-depth scan; `no_dangling` per path component | **selftest** (section 19c, each check run once against the unfixed be46fbb and seen to fail) |
| (spec) relaunch idempotent, auth kept | only `settings.json` / `mcp.json` rewritten | **selftest** |

## 6. Install (once, on the Mac)

1. Pi 1.7.0 on `PATH` (`pi --version`), and `~/code/pi-extensions/{reviewStages,lysten-guardrails}` present. They already are; the global Pi uses them.
2. Store the OpenRouter key in the keychain. `-w` last makes `security` prompt, so the key stays out of shell history:

   ```
   security add-generic-password -U -a "$USER" -s fleet-openrouter-key -w
   ```

3. Check the resolution: `~/code/agent-workflow/bin/pi-orchestrator.sh --plan`.
4. Linear login, into the profile's own agent dir. Either start the orchestrator (§7) and run `/mcp login linear`, or from a shell:

   ```
   pi --agent-dir ~/.local/state/fleet-pi-orchestrator mcp login linear
   ```

   The second form needs the agent dir to exist, so run the launcher once first. Tokens land in `~/.local/state/fleet-pi-orchestrator/mcp-auth.json`.
5. Do NOT add a Rex program-resume rule for this Pi (see §8).

## 7. Launch, and live verification checklist

Launch from a **Rex terminal** (Rex app → new session, any cwd):

```
~/code/agent-workflow/bin/pi-orchestrator.sh            # new session
~/code/agent-workflow/bin/pi-orchestrator.sh -- --continue   # resume the last one
```

Outside Rex it warns and starts anyway, but then `launch-worker.sh` will not pick the rex backend.

Live checks for the orchestrator to run on the Mac after merge-readiness, in order:

| # | Step | Expected observation |
|---|---|---|
| 1 | Store the key (§6.2), then `security find-generic-password -s fleet-openrouter-key >/dev/null && echo stored` | `stored` (do not print the key) |
| 2 | `bin/pi-orchestrator.sh --plan` from a Rex terminal | exit 0; `model: openrouter/google/gemini-4-carbon`; both `skill:` lines; `mcp-server: linear …`; `package-in` ok ×2; `package-out:` pi-hindsight-memory, pi-cmux, pi-subagents, pi-mcp-adapter; one `context-file: …/orchestrator/AGENTS.md`; `rex: in a Rex terminal`; `ls ~/.local/state/fleet-pi-orchestrator` still fails if it never ran |
| 3 | Start it: `bin/pi-orchestrator.sh`; then `/mcp login linear` (once) | Pi starts in `orchestrator/` with no "description is required" skill warnings; the browser OAuth completes; `/mcp` shows `linear` connected; `~/.local/state/fleet-pi-orchestrator/mcp-auth.json` exists |
| 4 | Ask: "check intake — list only, do not spec or move anything" | Pi calls `mcp__linear__*` and lists the `agent-intake` issues in Todo (and Backlog + `pending-artifact`), matching Linear's own view |
| 5 | Ask: "run the spec-writer skill on LYS-<n>; write the spec to `orchestrator/specs/<client>--<slug>.md`; do NOT post it or move the issue" | Pi loads `spec-writer` (reads its SKILL.md / `spec-template.md`); the file has the template's sections, an assumptions list and a routing score; Linear shows no new comment and no state change |
| 6 | Check Rex's session picker while Pi works, and after it stops | The Pi orchestrator's own session shows working / done (Pi's native OSC 7501) |
| 7 | Ask: "run `bin/launch-worker.sh --plan` for that spec at the tier you scored" | Pi prints `backend: rex` chosen by the detected Rex environment; repo, tier and model match `t3/t3.env`; nothing is launched |
| 8 | Ask for one real dispatch of a small Tier-C task (or a deliberately trivial fleet task), then "state of that worker" | `launch-worker.sh` prints `handle: rex:<session>/<block>/<pid>` and `worktree:`; a Rex session `{client}/{slug}` appears; Pi runs `bin/fleet-ctl.sh state <handle>` and reports working → done; Pi then verifies per the dispatch skill (git log, gates) before claiming anything |
| 9 | `ls -la ~/.pi/agent` and `shasum ~/.pi/agent/settings.json ~/.pi/agent/mcp.json` before step 3 and after step 8 | unchanged (also `stat -f %m` on the directory contents). `~/.pi/logs/mcp-audit.log` may have grown (§8) |
| 10 | Open the Claude Code orchestrator as usual and ask it to summarize its standing procedures | it quotes `AGENTS.md` content (the `@AGENTS.md` import resolves); `/memory` lists `orchestrator/CLAUDE.md` with the import |

## 8. Risks and known gaps (verified by reading source, not live)

**What the refusals do and do not cover.** The launcher guards against ACCIDENTAL misconfiguration:

- a wrong or inherited environment variable (`FLEET_PI_HOME`, `PI_CODING_AGENT_DIR`, `HOME`, `PI_CODING_AGENT_SESSION_DIR`, `CMUX_*`);
- a stale or dangling symlink;
- a case variant of a path;
- a command line copied with `--session <path>` or `--api-key`;
- a traced shell.

It is **not a sandbox**. These are outside it:

- **Writers during the run.** Anyone or anything that can write inside the agent dir or `$HOME` while Pi runs.
- **Time-of-check to time-of-use.** The launcher's checks and symlink scan run once, before `exec`. Nothing stops a symlink created afterwards, before or during Pi's own writes.
- **The extensions' own `homedir()` use.** The referenced extensions, which this issue may not rewrite, use `homedir()` themselves: `lysten-guardrails` appends to `~/.pi/logs/mcp-audit.log` and reads `~/.pi/lysten-guardrails.json` and `~/.pi/agent/mcp.json`, and `reviewStages` reads `~/.pi/agent/review.json`.
- **Rex program resume.** It restarts Pi without the launcher.

These residuals are each detailed below.

- **`lysten-guardrails` touches `~/.pi` outside `~/.pi/agent`.** It uses `homedir()`, not the agent dir:
  - **Writes:** it appends every MCP call to `~/.pi/logs/mcp-audit.log`. The global profile already writes that log; it is a log, not config.
  - **Reads:** `~/.pi/lysten-guardrails.json` (its config, if present) and `~/.pi/agent/mcp.json` (server names, for audit labels only).
  - **Gap:** its file deny lists protect `~/.pi/agent/auth.json` but not `<agent-dir>/auth.json` / `mcp-auth.json`.

  All of these could change only in the guardrails package, and rewriting it is a non-goal. Recorded here instead.
- **`reviewStages` reads `~/.pi/agent/review.json`** (`homedir()`) for its `/review` command config. This is a read, not used by the orchestrator procedures.
- **Rex program resume bypasses the launcher.** Pi reports an OSC 7577 resume command (`pi --session <id> --agent-dir …` plus the flags). Rex runs it without Pi's environment, so a resumed orchestrator would have no OpenRouter key and no environment scrub. Rex resumes only commands a rule trusts, and none is configured. Keep it that way; resume with `bin/pi-orchestrator.sh -- --continue`.
- **`PI_CODING_AGENT_DIR` reaches Pi's child processes** (Pi passes `--agent-dir` on). A `pi` started from the orchestrator's shell would use the orchestrator profile. Pi worker dispatch is a non-goal, and T0/T1 pi workers run in cmux, launched outside this session.
- **`OPENROUTER_API_KEY` reaches commands Pi runs** (its bash tool). Rex workers should not inherit it: `drivers/rex.sh` hands the worker command to the Rex server (`rex new … -- <argv>`), and the driver's own comments treat the worker's environment as the server's. This is not verified live; §7 step 8 can check it with `env | grep -c OPENROUTER` inside the worker session.
- **Carbon on this workload is unproven.** Following a 376-line skill to the letter is the live test (§7).

## 9. Rollback

Stop using `bin/pi-orchestrator.sh`, then delete the state dir:

```
rm -r ~/.local/state/fleet-pi-orchestrator        # or your FLEET_PI_HOME
security delete-generic-password -s fleet-openrouter-key   # optional
```

There is nothing global to restore: no `pi install`, no edit to `~/.pi`, no edit to Claude Code config. The Claude Code orchestrator never depended on any of this. Reverting the branch's commits would also restore `orchestrator/CLAUDE.md` as the full file, but that is not needed for rollback, because the import is equivalent.

## 10. Non-goals (copied from LYS-750)

- Pi worker dispatch.
- Custom lifecycle status extension.
- Fleet dashboard.
- Remote worker dispatch.
- Rewriting guardrails or reviewStages.
- Replacing existing model routing.
