# agent-workflow — Fleet Machinery

**Control planes: T3 Code and cmux, both first-class.** `bin/launch-worker.sh`
detects which app the orchestrator is running in (explicit
`FLEET_BACKEND=t3code|cmux` overrides; legacy `FLEET_CONTROL_PLANE=t3|cmux`
still honoured), launches through that backend's driver in `drivers/`, and
produces the same result on
either: isolated worktree, pinned model, same skills, same gates, same
close-out. History: `patches/t3-control-plane-migration.md`.

**herdr (third backend, under audition for LYS-700).** Selected only by an
explicit `FLEET_BACKEND=herdr` — never auto-detected. It does the full
launch: worktree via `bin/dispatch.sh`, then the tier's agent CLI (`claude`
/ `codex`) with its pinned `--model` and permission mode
`${FLEET_HERDR_PERMISSION_MODE:-auto}` in a pane of the dedicated herdr
session `${FLEET_HERDR_SESSION:-fleet}` (headless server started on demand
with a scrubbed environment, and only a server the driver started is reused;
never the `default` session). Watch or answer it with
`herdr session attach fleet`; `bin/fleet-ctl.sh` supports all four
operations on `herdr:` handles. With herdr 0.9.5, claude/codex state is
screen-heuristic, so `state` reads `working` until the worker blocks or
exits — it never reports `done` (mapping table in `drivers/herdr.sh`). Pin:
`drivers/herdr.env`.

**Rex (fourth backend, LYS-725 phase 1: the Mac's local Rex server).**
Selected by `FLEET_BACKEND=rex`, and automatically when the orchestrator runs
inside a Rex terminal (`REX_BLOCK` or `REX_SESSION` set — Rex 0.1.0-preview.23
sets only `REX_BLOCK`; `REX_SERVER` alone is not a signal; checked before the
cmux and T3 signals; LYS-737). It does the full launch: worktree via `bin/dispatch.sh`, then ONE
Rex session per worker labelled `{client}/{slug}` (cwd = the worktree) running
the tier's CLI with its pinned `--model` and permission mode
`${FLEET_REX_PERMISSION_MODE:-auto}`. Open a worker from the Rex app's or the
iOS app's session picker. claude workers report `working / blocked / done`
themselves through OSC 7501 (Rex's Program Status Protocol) via the hooks in
`drivers/rex-status.sh` + `drivers/rex-claude-settings.json`, passed per launch
with `claude --settings` — nothing global is edited — so `bin/fleet-ctl.sh
state` can positively say `blocked` and `done` (mapping table in
`drivers/rex.sh`). `done` is still a claim: completion is verified on the
filesystem (SUMMARY.md, git log, gates). The driver never starts a Rex server
(open Rex), and refuses remote Rex hosts until phase 2. `prompt` and `kill` act
only on sessions the driver launched (a launch record per session under
`~/.local/state/fleet-rex`); `kill` closes the worker's block and removes the
session only when it is then empty. Pin: `drivers/rex.env`.

**Grok Bot + Cursor cloud agents (phone path).** Not a fifth driver. Zach
texts an ask; Grok Bot writes the spec and launches a Cursor cloud agent on
the client's GitHub repo. The agent pushes `agent/{client}-{slug}` and opens
a draft PR from its own VM. There is no local worktree, so
`bin/launch-worker.sh` will not select this path and it is not in
`FLEET_BACKENDS`. Source of truth: `grokbot/workflow.yaml`. Flow:
`grokbot/README.md`.

**Pi orchestrator (LYS-750, phase A).** An alternative to the Claude Code
orchestrator, not a replacement: Pi (`google/gemini-4-carbon` via
OpenRouter) running in a Rex terminal with the same context
(`orchestrator/AGENTS.md`), the same two skills (loaded by path from this
checkout) and the same scripts. It orchestrates only; workers stay
claude / codex through `bin/launch-worker.sh`, which picks the rex backend
because Pi runs in Rex. Launch from a Rex terminal with
`bin/pi-orchestrator.sh` (`--plan` shows what it resolved without starting
anything). Its profile is committed in `pi/orchestrator/` and materialized
at `${FLEET_PI_HOME:-~/.local/state/fleet-pi-orchestrator}` (auth,
sessions; no Linear MCP server since LYS-791: Pi reads Linear only through
`bin/fleet-intake.sh`, internal-class issues only, and Pi's environment
carries `FLEET_ORCHESTRATOR=pi`); the global Pi profile in `~/.pi/agent` is not used. The
OpenRouter key comes from keychain item `fleet-openrouter-key` and from
nowhere else (LYS-787): an `OPENROUTER_API_KEY` in the launching shell is
ignored (one line names it), a missing item refuses the launch, and every
other credential-like variable (`GH_TOKEN`, `GITHUB_TOKEN`, `LINEAR_API_KEY`,
`SSH_AUTH_SOCK`, other providers' keys …) is removed before Pi starts, names
printed. The `env -u OPENROUTER_API_KEY` workaround is no longer needed. The
launcher's `CREDENTIALS` table lists each credential (variable, keychain item,
enabled or not); adding one is a row. Install, live checks and rollback
(delete that directory):
`patches/pi-rex-migration.md`.

**Pi workers (LYS-771).** Tiers whose route harness is `pi` (T0 on LM
Studio, T1/T1C on OpenRouter) launch through `bin/launch-worker.sh` on the
rex backend only. The Rex session runs `bin/pi-worker.sh`, which
materialises the committed worker profile `pi/worker/` (settings with
`reviewStages` + `lysten-guardrails` referenced by path, a fleet-worker
system prompt, and `models.json` for the route: OpenRouter pinned to the
route's upstream with fallbacks off, or LM Studio at `127.0.0.1:1234`) into
`${FLEET_PI_WORKER_HOME:-~/.local/state/fleet-pi-worker}/{client}/{slug}`,
checks the route's keychain item and has Pi read the OpenRouter key from it
per request (`models.json` `apiKey` command; never an argument or an
environment variable, LYS-786), refuses when LM Studio does not answer or list the
model (the LM Studio route also drops every proxy variable), refuses a
stored credential in the agent dir, runs system tools by absolute path,
scrubs the environment and execs `pi`. `--plan` shows what it would
do without reading the keychain or contacting anything.

**Worker push restrictions (LYS-786).** Workers never push; the
orchestrator does. Three layers, for claude, codex and pi workers alike:
(1) the rex and herdr drivers start the worker with no ssh-agent socket,
no GitHub token and no askpass helper, with `GIT_TERMINAL_PROMPT=0`, an
empty git credential helper, every push rewritten to a helper that does
not exist, and an empty private `GH_CONFIG_DIR`; (2) `bin/dispatch.sh`
gives each worktree its own git config (outside the worktree) that
rewrites every push URL to that missing helper, plus a refusing `pre-push`
hook, while the repo's other hooks still run; the main checkout's config
gains only `extensions.worktreeConfig = true`; (3) the orchestrator pushes
from the main checkout with `git -C "$REPO" push origin
"refs/heads/$BRANCH:refs/heads/$BRANCH"` (dispatch skill, Permission
posture). Pi reads its OpenRouter key itself, so the worker's shell
commands do not inherit it. These controls stop a worker that pushes
because its model decided to. They do not stop a worker that goes looking
for credentials (`~/.ssh` keys, the keychain, `~/.config/gh`), sets a
`pushurl` itself, or runs `git send-pack` (no URL rewrite, no hook; it works
over ssh with the unencrypted `~/.ssh` key); `dispatch.sh` refuses a repo
whose remotes already set a `pushurl`. So the
orchestrator still checks that the branch was not pushed, Pi workers take
supervised internal work only, and unattended client work waits for
stronger isolation (LYS-786 report). t3code worktrees are cut by the T3
server and get only the repo's deny rules.

Everything for Zach's agentic development system: per-repo agent standards
(formerly phase 1), and the dispatch/intake fleet machinery (formerly
phase 2). Kit directories were promoted to the repo root in the 2026-08
restructure; the old `phase1-kit/` and `phase2-kit/` paths are gone.

## Layout

- `orchestrator/` — the orchestrator's home: `AGENTS.md` (role, client →
  repo mapping, routing rubric, standing procedures — the single source of
  truth, read by Pi directly), `CLAUDE.md` (imports it for Claude Code
  with `@AGENTS.md`), `linear-intake.md`
  (queue conventions, phone capture recipe), `inbox/` (worker completion
  markers, gitignored) and `specs/` (staged specs, gitignored)
- `skills/spec-writer/` — SKILL.md + spec-template.md: raw capture →
  one-shot spec with assumptions list
- `skills/dispatch/` — SKILL.md: dispatch, verify, and close-out procedures
- `bin/` — deterministic scripts: `launch-worker.sh` (the only worker
  launch path), `closeout.sh` (worktree/branch teardown only when the host, through
  `gh`, reports the task's pull request merged with the branch's content;
  records the merge in the ledger; `--discard` for work Zach throws away;
  refuses on hooks or push / credential config added to the main checkout
  unless `--accept-repo-config`; LYS-793),
  `announce-done.sh` (worker → orchestrator hand-off via marker file in
  `orchestrator/inbox/`), `codex-audit.sh` (cross-vendor review pass;
  verdict schema in `codex-audit.schema.json`), `dispatch.sh` (cmux
  fallback worktree creation), `fleet-ctl.sh` (state / output / prompt /
  kill on a launched worker, by handle; rex only: `fleet-ctl.sh blockinfo`
  says why a worker is blocked — `kind=human|transient|unknown|none` plus a
  fixed reason token — and `fleet-ctl.sh retry` sends one fixed continue turn
  to a `transient` one (a class token the claude status hook derives from the
  structured error fields: rate-limit, overloaded, unavailable, network; never
  auth, 403, policy, quota, billing or a daily / weekly / monthly usage
  window, never Pi or codex; a retry sends Enter, so a prompt appearing
  between the last check and the end of the paste-and-Enter could take it —
  unlikely, not impossible; a refused retry leaves no text behind),
  bounded in the task ledger to 2 per task, `FLEET_RETRY_MIN_WAIT` (60 s)
  apart; past that the task goes to Zach), `fleet-selftest.sh` (mock-backend
  proof of the driver seam, the t3code and herdr state mappings, the t3code
  driver against a stub WS client, the herdr driver against a fake
  `herdr`, the rex driver against a fake `rex` and the rex status hook on a
  real pty; run by `gates.sh`), `t3-bump.sh` (T3 and herdr pin drift check, Rex API-fingerprint check and live contract probe,
  and pin bumps — see "Pins" below), `pi-orchestrator.sh` (starts Pi as
  the alternative orchestrator — see "Pi orchestrator" above),
  `fleet-gh-token.sh` (prints a one-hour installation token for the fleet's
  GitHub App `lysten-fleet` in org `lystening`; private key from keychain
  item `fleet-github-app-key`, IDs from `fleet-gh-token.conf`; live since
  LYS-796, installed on the `lystening/*` repositories, not on the kit repo;
  `--git-credential <get|store|erase>` makes it a git credential helper that
  answers only https + github.com, used by `fleet-push.sh`),
  `fleet-push.sh` (the orchestrator's push and draft pull request AS THE
  APP for `lystening/*` repositories, LYS-796: `fleet-push.sh <repo_root>
  <branch> [--draft-pr --title <text> --body-file <file>]`; main checkout
  only, `agent/<client>-<slug>` branches only, never the default branch,
  one explicit URL and refspec, never forced, every other credential helper
  cleared, hooks off; the push runs from a throwaway bare repository that
  borrows the source's objects, so the source repository's config and hooks
  (which a worker's worktree shares) cannot change who authenticates, where
  the token goes or what is pushed; git's answer must name exactly the push
  URL and one ref; git run with an empty HOME (`/var/empty`) so `~/.netrc` is
  not read; python runs isolated (`-I`); no change to the repo; any other owner — the kit repo
  included — is refused with the pointer to the manual push),
  `fleet-linear.sh` (Linear writes AS THE ENGINEERING AGENT, LYS-796:
  `whoami`, `comment <LYS-n> --harness <claude|pi> --body-file <file>`,
  `state <LYS-n> <In Progress|In Review|Merged>`; Done, Todo, Backlog,
  Canceled and Duplicate are refused as human decisions; one fresh
  client-credentials token per invocation, revoked on exit, never cached;
  client ID and the fixed scopes in `fleet-linear.conf`, secret from keychain
  item `fleet-linear-engineering`; writes logged without body or credential
  to `~/.local/state/fleet-linear/writes.log`; every revoke touches
  `last-revoke` there and the next mint waits until it is
  `FLEET_LINEAR_REVOKE_SETTLE` seconds old (default 3, 0-30), so back-to-back
  commands are spaced automatically — Linear can hand out a dead token right
  after a revoke; a token rejected on its first request with 401 is replaced
  once; 403 / FORBIDDEN is final)
- `bin/fleet-intake.sh` — the gated intake (LYS-791), the only kit path to
  Linear issue content, read-only: `list` (agent-intake in Todo, then
  pending-artifact in Backlog), `show <LYS-n>`, `approval <LYS-n> [--scope
  <hash>]`. Per issue it asks first for project, labels and state only,
  resolves the class (`routing/projects.tsv` -> client ->
  `routing/classes.tsv`, raised by a `data-class-client-confidential` /
  `data-class-restricted` label; no project or no row = withheld as
  `unmapped`) and fetches content only when the asking orchestrator
  (`FLEET_ORCHESTRATOR`, `routing/orchestrators.tsv`) may receive that class;
  a withheld issue prints identifier, class and reason only. Every decision
  is an `intake` line in the decision log. The approval line comes from the
  issue history (the newest human move to Todo; a later title or description
  edit voids it) and prints the four `--approval-*` values for
  `launch-worker.sh`. Key: keychain item `fleet-linear-intake-read` (a
  read-only personal key), on curl's stdin only. Limits: `orchestrator/AGENTS.md`,
  "Gated intake".
- `bin/fleet-task.sh` — the shared task ledger (LYS-789): one private
  `key=value` record per dispatched task under
  `${FLEET_TASK_DIR:-~/.local/state/fleet-tasks}`, claimed by
  `launch-worker.sh --issue LYS-n` (a second open claim for the issue or
  the client/slug is refused) and changed only through `list` / `show` /
  `phase` / `own` / `release` / `takeover` / `delivery` / `evidence` /
  `unlock`, with one owner (the orchestrator's Rex block), a phase table,
  a separate delivery field, an append-only event log, and atomic,
  lock-protected writes. No worker state and no approvals are stored;
  the header is the reference.
- `bin/fleet-watch.sh` — the completion watch (LYS-792): after every
  dispatch the orchestrator starts it; it polls the caller's ledger tasks
  in phase `dispatched` / `follow-up` (the inbox marker's file name, then a
  time-bounded `fleet-ctl.sh state`; read-only) and exits after the first
  pass with a `done` / `blocked` / `dead` / marker, one line per such task
  `fleet-event <task> state=<…> marker=<finished|gates-failed|none> issue=<LYS-n>`
  (or `fleet-event timeout`, default 4 h; `--once` for one pass). Picking
  an event up = `fleet-task.sh phase <task> verifying`; a follow-up =
  `phase <task> follow-up`, which re-arms the watch. Claude
  Code runs it as a background task; Pi uses `--notify-block`, which also
  pastes the line into the owner's Rex block without Enter. The event is a
  claim that triggers only the verify procedure for a ledger task the
  session owns; read the marker's name before consuming it. Tasks launched
  without `--issue` are not watched.
- `bin/fleet-reconcile.sh` — read-only reconcile (LYS-793), run first in a
  new or restarted orchestrator session: one line per open ledger record
  with the ledger phase and owner, the worker state (`fleet-ctl.sh state`),
  the worktree (present, commits ahead of the base, dirty), the branch on
  the remote (`git ls-remote`, or unknown), inbox marker names, the pull
  request from the host through `gh` (unknown when `gh` fails, never
  "none"), one suggested next action and the Linear issue to check — it
  does not read Linear (read the issue with `bin/fleet-intake.sh`, LYS-791). Also lists records whose worktree is
  missing, fleet worktrees with no record, and Rex launch records with no
  live session. Changes nothing in the ledger, the inbox, any worktree or
  repository, any Rex or herdr session, or on GitHub; the backend state
  query it calls may create and remove its own temp file under `$TMPDIR`.
- `drivers/` — one file per control-plane backend (`t3code.sh`, `cmux.sh`,
  `herdr.sh`, `rex.sh`, `mock.sh`) behind the five-operation fleet driver contract
  defined in `drivers/_contract.sh` (spawn / prompt / state / output / kill,
  handle format, exit codes, launch-path guard); `herdr.env` is the herdr
  version / protocol / API-schema pin, `rex.env` the Rex CLI version / API
  revision / API-fingerprint pin; `rex-status.sh` + `rex-claude-settings.json`
  are the OSC 7501 status hooks a Rex claude worker runs. The Grok Bot cloud
  path is intentionally not a driver; `drivers/_contract.sh` says why.
- `pi/orchestrator/` — the Pi orchestrator's committed profile:
  `settings.json` (model, extension packages), `mcp.json` (no server since
  LYS-791: Linear is read only through `bin/fleet-intake.sh`),
  `APPEND_SYSTEM.md` (the Pi-only differences)
- `grokbot/` — phone orchestrator: `workflow.yaml` (Linear states, clients,
  review policy, digest), `cloud-worker-prompt.md` (appended to every Cursor
  cloud-agent launch), `README.md` (day / evening / close-out)
- `gates.sh` — this kit's own gates: syntax checks + the driver self-test
- `ci/agent-ci.yml` — CI for agent-written branches; install at
  `.github/workflows/agent-ci.yml` per repo, trimmed per tier
- `templates/` — per-repo bootstrap artifacts: `AGENTS.md.template`
  (canonical context file with tier tag) and `gates.sh.template`
  (deterministic quality gates)
- `claude-hooks-settings.json` + `.claude/hooks/cmux-notify.sh` — cmux
  lifecycle notification bridge (T3 has thread status and mobile push
  natively, so this is cmux-only)
- `worker-permissions.settings.json` — worker permission envelope; commit
  a repo-specific copy at `.claude/settings.json` in each repo
- `t3/` — T3 Code control-plane machinery (Phase 0 of
  `patches/t3-control-plane-migration.md`): `t3.env` (pinned t3 version,
  port, state dir, token lookup — tier pins moved to `routing/routes.tsv`),
  `ws-client.mjs` (direct WS client speaking the T3 orchestration V2
  contract, verified against t3@0.1.8; the dispatch transport),
  `clients.map` (client → repo_root, mirrors orchestrator/AGENTS.md)
- `routing/` — `routes.tsv`, the route table (LYS-769): one row per tier
  naming harness (agent CLI), provider (who receives the task data), model,
  and where they apply the OpenRouter upstream and keychain item name. The
  single source of truth for tier pins; data that `bin/launch-worker.sh`
  parses, never sources. `classes.tsv` (client → data class, the floor) and
  `providers.tsv` (provider and key → highest class it may receive, with
  plan, source and checked date) are the data-class policy (LYS-770),
  applied by `bin/fleet-policy.sh` in the launcher and `bin/codex-audit.sh`;
  every launch decision, and every `bin/codex-audit.sh` decision (an `audit`
  line, allowed or denied, in the same 14-field format), is appended to
  `${FLEET_ROUTING_LOG:-~/.local/state/fleet-routing/decisions.log}`
- `computers.md` — the fleet's hosts (role, Tailscale, SSH, specs, T3
  server and version, default backend, tools), the T3 pin and its bump
  cadence
- `bin/launch-worker.sh` — v3, the only permitted worker launch path;
  backend auto-detected from the environment (`FLEET_BACKEND`, or legacy
  `FLEET_CONTROL_PLANE`, overrides; `--plan` shows the resolution without
  launching), then launched via `drivers/{backend}.sh`.
  `bin/t3-serve.sh token` mints the bearer token (`--store` puts it in the
  macOS keychain where `t3/t3.env` reads it); `bin/t3-serve.sh serve` runs
  a standalone pinned server (not needed when the desktop app is running —
  the orchestrator talks to the desktop app's server on 127.0.0.1:3773);
  `bin/t3-smoke.sh` is the repeatable zero-provider-cost smoke test (scratch
  server on its own port, temp base-dir and T3CODE_HOME, real provider
  instances disabled). Re-run it after any `T3_VERSION` bump in `t3/t3.env`
  — `bin/t3-bump.sh to <version>` does that for you
- `patches/` — small patches worth keeping alongside the machinery
- `archive/` — completed task artifacts (specs, summaries) and
  `phase1-bootstrap.md`, the historical one-shot bootstrap spec

## Pins (weekly): T3, herdr and Rex

The T3 Code desktop app auto-updates; the WS contract is not stable across
versions, so `t3/t3.env` pins `T3_VERSION` and follows the desktop app
deliberately. herdr has no version pin of its own, so `drivers/herdr.env`
pins `HERDR_VERSION`, the socket protocol and a sha256 of
`herdr api schema --json`, and each host is held at that version
(`computers.md`). Once a week (a habit — nothing is scheduled):

```
bin/t3-bump.sh check                # all three: pin vs local, latest, remote hosts (Rex: CLI + local server)
bin/t3-bump.sh to <version>         # T3, on a branch: rewrite pin, smoke, restore on red
bin/t3-bump.sh herdr-to <version>   # herdr, on a branch, after installing it locally:
                                    # re-pin from the installed binary, self-test, restore on red
bin/t3-bump.sh rex-verify           # Rex: live contract probe of every driver operation against the local
                                    # server (one throwaway fleet-verify/… session, removed afterwards)
bin/t3-bump.sh rex-refresh          # Rex, on a branch, after a real API change is ported: rex-verify must
                                    # pass, then re-take the API fingerprint, self-test, restore on red
```

Rex has no version pin (LYS-727): Rex Beta.app updates itself about daily, so
`drivers/rex.env` records the API fingerprint of the server methods the
driver calls, and the version only as "last verified with". `check` prints
the Rex CLI and server versions as `note:` lines (including a server older
than its CLI — restart it from the app between dispatches) and reports DRIFT
only for a changed fingerprint or a server without `program_status`. The
fingerprint catches a removed method or changed inputs, not a method that
behaves differently; `rex-verify` checks behaviour (session create, process
facts, working/blocked/done reports, screen and scrollback, prompt, key,
write, exit, kill, session removal), and `rex-refresh` records nothing until
it passes. After `REX API DRIFT`, run `rex-verify` first.

`check` exits 0 when every pin matches, 1 on drift in any tool (the last
line names which), 3 when a local version cannot be read. After a green `to`, follow the steps it prints:
re-mint the token (`bin/t3-serve.sh token --store` — tokens are only
accepted by the t3 version that minted them), restart remote servers
(`computers.md`), commit on the branch. Between bumps,
`drivers/t3code.sh spawn` warns loudly on drift but never refuses;
`drivers/herdr.sh spawn` does the same for herdr (`HERDR VERSION DRIFT`), and
`drivers/rex.sh spawn` for Rex (`REX API DRIFT` → `bin/t3-bump.sh
rex-verify`; `REX SERVER HAS NO program_status`; a server older than its CLI
is one `note:` line).

## One-time machine setup

1. Run the T3 Code desktop app (it hosts the server on port 3773) with
   the `claudeAgent` and `codex` provider instances enabled and
   authenticated. Pair the mobile app via T3 Connect. The model slugs pinned
   in `routing/routes.tsv` must match what the server reports.

2. Mint and store the orchestrator's bearer token:

   ```
   bin/t3-serve.sh token --store
   ```

3. Verify the transport: `bin/t3-smoke.sh` (scratch server, zero provider
   cost), then `T3CODE_THREADS_TOKEN=$(security find-generic-password -s fleet-t3-token -w) node t3/ws-client.mjs probe`
   against the live desktop server.

4. For cmux: install `.claude/hooks/cmux-notify.sh` user-wide and merge the
   `claude-hooks-settings.json` hooks block into `~/.claude/settings.json`;
   install the pi-cmux extension (joelhooks/pi-cmux) for pi lanes; pair
   the cmux iOS companion.

5. Install the skills where Claude Code finds them (repo copies are the
   source of truth; re-sync after ANY edit — see "Maintaining this skill"
   in `skills/dispatch/SKILL.md`):

   ```
   rsync -a --delete ~/code/agent-workflow/skills/dispatch/ ~/.claude/skills/dispatch/
   rsync -a --delete ~/code/agent-workflow/skills/spec-writer/ ~/.claude/skills/spec-writer/
   ```

6. The orchestrator is a Claude Code session on Opus with cwd
   `orchestrator/`, left running. In T3: add `~/code/agent-workflow` as a
   project and open a thread there (client repos get their T3 projects
   created automatically by `launch-worker.sh` on first dispatch). In cmux:
   the stable `orchestrator` workspace, plus one stable workspace per
   client from the table in `orchestrator/AGENTS.md`. The alternative Pi
   orchestrator has its own one-time install (keychain key; no Linear login
   since LYS-791):
   §6 of `patches/pi-rex-migration.md`.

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
assumptions to the issue, launches the worker in an isolated worktree
(`bin/launch-worker.sh` creates the T3 thread), verifies by reproducing
gates itself, and closes out (`bin/closeout.sh`) only after Zach approves
the diff and the host reports the pull request merged. If any step stumbles, pin the exact working command into
`skills/dispatch/SKILL.md` so every future dispatch is deterministic.

## Phase 3 (later)

Standardized cross-vendor review prompts (W3-full), the diff-digest prompt
(W3-lite), `review-level.sh` escalation triggers, and the model scorecard
tooling (the dispatch skill already appends to
`~/code/agent-workflow/scorecard.log` so data accumulates from day one).
