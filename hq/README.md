# Lysten HQ — Rex command center (R1)

LYS-804 (parent), LYS-805 (this release). **Status: prototype. Built on the
Debian NUC, continued on the Mac (2026-12-11) while Phase C was still in
progress. Self-tested on both; not accepted. LYS-805 stays blocked on Phase C
(LYS-795): the live checks, the rebase and the Rex config line below are
still open.**

HQ is a presentation and navigation layer over the existing fleet:

- a **read-only status adapter** over the task ledger and the driver contract,
- a **terminal fleet monitor** that is also a worker picker,
- a **native worker picker** in the Rex command palette (`rex.ui.pick`),
- **return to HQ**, from a shell or as a native Rex action,
- an **idempotent three-pane layout**: orchestrator, fleet monitor, human shell.

It never dispatches, prompts, retries, kills, takes over, merges, approves or
authorizes. It writes nothing to the ledger, keeps no state file, runs no
daemon or scheduler, makes no model call and needs no credential.

```
┌───────────────────────────┬──────────────────────────┐
│                           │ hq-monitor               │
│ orchestrator              │ (bin/hq.sh monitor)      │
│ (yours; HQ never starts   ├──────────────────────────┤
│  one)                     │ hq-shell (your shell)    │
└───────────────────────────┴──────────────────────────┘
```

## Use

```sh
bin/hq.sh open --adopt   # run INSIDE the existing orchestrator's Rex pane:
                         # adds the monitor and shell beside it, in its session
bin/hq.sh open           # anywhere else: a new session `lysten-hq`; the left
                         # pane is a plain shell in orchestrator/ — start the
                         # orchestrator there yourself
bin/hq.sh home           # show the HQ session in the Rex app
bin/hq.sh home --open    # the same, opening HQ first if it is not open
bin/hq.sh pick           # one read, press a row's key, jump to that worker
bin/hq.sh goto fleet/x   # the same, by task name
bin/hq.sh status         # one snapshot as a table;  --json for the data
bin/hq.sh doctor         # read-only check of what HQ depends on
```

Running `open` again is always safe: panes are found by their block labels
(`hq-monitor`, `hq-shell`, `hq-orchestrator`) and only a missing one is
created. New panes are created with `--focus=false`. In the monitor: a row key
(`1`-`9`, `a`-`z` without `q`/`r`) focuses that worker's session, `r` refreshes
now, `q` quits. To restart the monitor press `q` (its pane closes) and run
`bin/hq.sh open`; nothing else is touched.

With the Rex config line installed (below), **Lysten HQ: Pick a Worker…** in
the command palette lists the same rows in the same order — task, then phase /
worker / review / issue / agent / age and the reason it needs attention; type
to filter, Return to go. Rows with no Rex session are listed too (nothing is
hidden) and say so when chosen. **Lysten HQ: Return to HQ** brings you back.

### What the monitor shows

| Column | Source | Meaning |
| --- | --- | --- |
| PHASE | ledger (`fleet-task.sh list`) | workflow phase: dispatched, verifying, follow-up, in-review, merged — or `unknown` (a phase word HQ does not know) / `error` (a ledger line HQ cannot read) |
| WORKER | backend (`fleet-ctl.sh state`) | live state: working, blocked, done, dead — or `no-handle`, `unsupported`, `unknown` when there is no usable answer |
| REVIEW | derived | `ready` (in-review with a PR), `no-pr`, `unknown` (in-review, the PR reference could not be read), `claimed` (worker says done, not yet verified), `gates-failed`, `verifying`, `merged` |
| AGE | ledger `updated` | time since the record last changed |
| AGENT / ISSUE | ledger (`fleet-task.sh show`) | harness/model, Linear id |
| NOTE | adapter | why it needs attention, `STALE`, what was last known, retries, delivery |

The three state columns are never merged. `done` and `claimed` are claims, not
verdicts — the dispatch skill's verify procedure is unchanged.

Rows are grouped **NEEDS ATTENTION** (blocked; unknown or failed reads; dead or
no handle while the ledger still waits on the worker; gates-failed; a leftover
ledger lock) → **REVIEW** → **WORKING** → **OTHER**.

Missing, failed and stale data are shown as such, never guessed:

- a state query that fails or passes its deadline is `unknown`, with the reason
  and, in the monitor, the last state it did read and how long ago;
- when the ledger itself cannot be read, the monitor keeps the last good rows
  on screen under `LEDGER READ FAILED … STALE by <age>` and marks each row;
- a task with no handle is `no-handle`; a worker whose session is gone is `dead`;
- **no ledger line is dropped.** A phase or delivery word outside HQ's lists
  shows as `unknown`, a malformed line (field count, task name, a task listed
  twice) as `error` — both under NEEDS ATTENTION with the reason in NOTE
  (`unexpected phase 'parked'`), and a header note counts them. The raw text
  of a bad field is never printed. A line whose name is unusable appears as
  `(unreadable line N)` and nothing is asked about it; a bad handle is not
  passed to the driver. (A record the *ledger itself* calls damaged makes
  `fleet-task.sh list` fail, which is the LEDGER READ FAILED case above.)

Display text is validated against the ledger's own shapes and reduced to
printable ASCII; worker text (screens, summaries, marker bodies, stderr) is
never read. A `restricted` task shows `client/(restricted)` and its issue id,
not its slug; a task whose class could not be read shows `client/(class
unread)` for the same reason (`HQ_SHOW_RESTRICTED=1` shows both). This is a
display rule: `status --json` and the picker's item ids carry the task name.
Messages follow it too: going to a masked row reports `abs/(restricted) ->
session…`, and a failed ledger read hides the path of the damaged record
(`bin/hq.sh goto <task>` from a shell repeats the name you typed). The client column is the
ledger's client slug — already the short alias used in `routing/classes.tsv`.

## Install

Nothing to build. Requirements: this kit checkout, `python3` (3.8+, standard
library only) and the Rex CLI the fleet driver already uses.

### Rex config (applied 2026-12-11, with Zach's approval)

This Mac had no Rex config (`rex config check`: `exists: no`), so nothing was
overwritten. `~/.config/rex/init.lua` is now:

```lua
-- scratch ledger for the visual trial; delete this line to read the real ledger
LYSTEN_HQ_ENV = { FLEET_TASK_DIR = "…", FLEET_INBOX = "…", FLEET_MOCK_DIR = "…" }
dofile(os.getenv("HOME") .. "/code/agent-workflow-hq/hq/init.lua")
rex.bind("ctrl+shift+h", "lysten_hq_home")
rex.bind("ctrl+shift+j", "lysten_hq_pick")
```

Loaded with `rex config reload` (the server re-reads the file; it does not
restart — same process, every session intact). `rex keymap` lists both keys
with no problem; neither key is a Rex for Mac default or was bound in the
config layer. They are now taken before the terminal sees them, so a program
that used ctrl+shift+h / j in a pane no longer gets them.

- **Path.** It points at this worktree until LYS-805 merges; change it to the
  main checkout then. `LYSTEN_HQ_KIT=/abs/path` in the Rex server's
  environment overrides where the actions look for `bin/hq.sh`.
- **`LYSTEN_HQ_ENV`** is optional: a table of environment variables for the
  actions' `bin/hq.sh`. It is set here only so the palette list shows the
  scratch test ledger instead of the real one while Phase C runs. Final form:
  the last three lines only.
- **Rollback.** `rm ~/.config/rex/init.lua && rex config reload` (there was
  no file before; `rmdir ~/.config/rex` too if you like). To keep the file
  and drop HQ, delete its lines and reload. A failed reload keeps the
  previous keys, and nothing else on the machine was changed.
- Try an edit without touching the config: `rex do hq/init.lua --action
  lysten_hq_home` (as a script the palette list is not available, so
  `lysten_hq_pick` uses its terminal fallback).

| Action | Palette title | What it does |
| --- | --- | --- |
| `lysten_hq_home` | Lysten HQ: Return to HQ | shows the HQ session; when HQ is not open it opens it first (`home --open`, the layout of `bin/hq.sh open`) |
| `lysten_hq_pick` | Lysten HQ: Pick a Worker… | native list (`rex.ui.pick`), attention-first; the choice is checked by `bin/hq.sh goto` (still in the ledger, exact session and pane still exist), its pane is focused, then the app shows that session |
| `lysten_hq_pick terminal=true` | — (bind or `rex do`) | the terminal picker: HQ with focus on the monitor pane |
| `lysten_hq_pick task=client/slug` | — | go straight to that task, no list |

`lysten_hq_pick` falls back to the terminal picker by itself when the palette
cannot show a list: `rex.ui.pick` missing (older server), or it answers
`unsupported`, `no_client`, `busy` or `failed`. Cancel and timeout do nothing.
A failure (HQ not open, task gone, session gone) fails the action with one
sentence; nothing is ever started.

## Configuration

| Variable | Default | Purpose |
| --- | --- | --- |
| `HQ_INTERVAL` | 15 | seconds between monitor refreshes, 5–600 |
| `HQ_STATE_TIMEOUT` | 5 | deadline of one worker state query, 1–60 s |
| `HQ_REX_BIN` | `FLEET_REX_BIN`, else `rex` on PATH, else the `Rex.app` / `Rex Beta.app` bundle | the Rex CLI HQ runs |
| `HQ_REX_SERVER` | `FLEET_REX_SERVER`, else the local server | a `unix://` socket only |
| `HQ_REX_CLIENT` | the only connected app | which Rex app to switch; `none` skips the app step |
| `HQ_SHOW_RESTRICTED` | unset | `1` shows restricted task slugs |
| `FLEET_TASK_DIR`, `FLEET_INBOX` | the kit's defaults | read as the kit reads them |

`open` passes these to the monitor pane explicitly, because a Rex pane starts
from the login environment, not the caller's.

## How it is put together

```
hq/hq_status.py   adapter: ledger + backend + markers -> one snapshot dict (schema 1)
hq/hq_view.py     terminal presentation: table, monitor loop, picker
hq/hq_rex.py      Rex navigation and layout
hq/hq.py          command line          bin/hq.sh   entry point
hq/init.lua       Rex actions           hq/selftest.sh   tests
```

`bin/hq.sh status --json` is the seam (schema 2: rows the adapter could not
fully read are kept, with `error` set and phase `unknown` / `error`). A future
native Rex block replaces `hq_view.py` (and can read the same JSON); the
adapter does not change. The Lua actions hold no logic of their own: they call
`hq.sh pick --json`, `goto --json --no-app` and `home --json --no-app` (one
JSON line each, run through a login shell so `python3` is on PATH) and only
add the palette list and the app's session switch.

The adapter runs exactly three kit commands: `fleet-task.sh list`,
`fleet-task.sh show <task>` and `fleet-ctl.sh state <handle>` (each in its own
process group with a deadline, at most four at a time, at most 200 tasks). It
also checks whether a completion marker *exists* in the inbox — the same
`{client}--{slug}.finished` / `.gates-failed` names `fleet-watch.sh` uses —
and never opens or removes one.

### Rex mechanisms used

Verified on the NUC (Linux, server API revision 14) and on this Mac (Rex
1.0.2-preview.2 CLI and server, API revision 37; the connected app reports
1.0.1-preview.2). "Private server" = `hq/selftest.sh`; "app" = needs the real
Rex app and was **not** run.

| Need | Mechanism | Verified |
| --- | --- | --- |
| find sessions / panes | `rex ls --json`, `rex block ls -s SESSION --json` (exit 3 = gone) | private server, both |
| layout | `rex new LABEL --window`, `rex split --split --ratio --label --focus=false`, `rex block rename` | private server, both |
| focus a pane in its session | `rex focus -s SESSION BLOCK` (`session.focus_block`) | private server, both |
| switch the app to a session (shell) | client action `session.select session_id= window_id=` via `rex -C CLIENT do`; needs the app's **Remote Control** setting | **argv only** — app |
| switch the app to a session (action) | `rex.client.queue("session.select", …)` inside the action; goes to the client that ran it | queued on the private server (the CLI reports "not delivered: no client"); delivery — app |
| native actions | `rex.action{name,title,category,keywords,args,run}` loaded with `dofile` | run both as a script and by a server from its config |
| native list picker | `rex.ui.pick{title,placeholder,items}` (docs: Custom UI; prompts need control API 17+) | called for real from a server's config: answers `no_client` with no app, and the fallback runs. **The list on screen — app** |
| run `bin/hq.sh` from an action | `rex.exec(argv,{timeout,env})`, `rex.json.decode` | both contexts |

Two things the installed build does **not** allow, found here:

- An action cannot call into another session (`session.list_blocks` on a
  session it is not attached to answers `409 stream is not attached`). The
  NUC prototype's Lua looked for HQ that way, never found it, and its test
  passed by accident. The actions now ask `bin/hq.sh` instead.
- `rex.ui.*` does nothing in a script (`rex do FILE --action …` answers
  `unsupported`), so the palette list only exists once the config line is in.

### Background dispatch and focus

HQ adds nothing here and changes nothing in the launch path. `drivers/rex.sh`
launches a worker with `rex new`, which creates a session without asking any
app to show it. Server side this is tested (the HQ session's active window and
focused pane are unchanged after two background sessions are created).
Whether the Mac app keeps its selected session is a live check (below). No
workaround was added.

## Limits

- **Picker reach:** only workers on the `rex` backend can be focused. For
  `t3code`, `cmux`, `herdr` and `mock` handles the row has no key and `goto`
  exits 3. Their WORKER column still works where the driver supports `state`.
- **Same machine only.** HQ reads the ledger and Rex server of the machine it
  runs on. No cross-machine view, no remote hosts.
- **Why blocked** is not shown: `fleet-ctl.sh blockinfo` is rex-only and newer
  than this prototype's assumptions; only the four-word state is read.
- **Labels are the only marker.** A pane someone else labels `hq-monitor` is
  taken for HQ's. Two sessions with HQ panes make `open` and `home` stop with
  an error rather than choose.
- **Two `open` at the same instant** are serialized: `open` holds an `flock`
  on an empty file, `~/.local/state/lysten-hq/open.lock` (one per account,
  whatever the server, `$TMPDIR` or `$HOME` say), while it runs, so the second one
  waits, then finds the panes by label and creates nothing (tested with four
  at once). The file holds no data and a crashed `open` leaves no stale lock.
- **A half-made HQ is completed, never cleaned up.** `rex new` sets the
  session label `lysten-hq` and the window label `Lysten HQ` in one call. If
  anything after that fails (a lost answer, the pane label), the next `open`
  finds the session by those two marks and finishes it. `open` never closes
  or kills a session. If Rex's answer to a listing is not a complete
  inventory, `open` stops and changes nothing rather than assume "no HQ yet".
  In HQ's own session a closed left pane is put back as a plain shell; an
  adopted session's orchestrator pane is never recreated.
- **Keys in the monitor** mean the row on screen: a key typed while a frame
  is being redrawn is dropped (press it again), escape sequences (arrows,
  PageUp) are ignored, and the frame never outgrows the pane — rows that do
  not fit have no key and are counted in a "… more" line.
  What it cannot cover: a pane created by hand, or by an `open` from another
  user account — then `open` / `home` stop on "more than one session holds HQ
  panes" as before.
- **The native picker is one read**, taken when the palette opens (about as
  long as `hq.sh status`; an action has 30 s in total). It does not refresh
  while open — the monitor is the live view.
- **Narrow panes** drop columns right to left: AGENT, ISSUE, NOTE, AGE, REVIEW.
  Below about 100 columns the reason a row needs attention is cut short; the
  group heading still says it needs attention.
- **Refresh cost:** each refresh runs one `list`, then one `show` and one
  `state` per open task. With many tasks on a slow backend raise `HQ_INTERVAL`.
- **Adopt mode leaves the orchestrator pane unlabelled** on purpose, so if both
  HQ panes are closed HQ is simply gone; run `open --adopt` again.

## Rollback

HQ has no installed state. To remove it: press `q` in the monitor, close the
`hq-shell` pane (and the `lysten-hq` session if `open` created one), remove
the `dofile` line from your Rex config and reload. Deleting `hq/` and
`bin/hq.sh` removes the code; no other kit file was changed by this work.

## Tests

`hq/selftest.sh` — synthetic only: a throwaway ledger, the mock driver, stub
kit scripts, and a private `rex server run` (own socket and state directory,
`--restore=false`) that it starts and stops. It is not wired into `gates.sh`
(left untouched while Phase C is in flight); `gates.sh` does syntax-check
`bin/hq.sh`.

**Passed on macOS** (Darwin 27, bash 3.2.57, Python 3.15, Rex
1.0.2-preview.2, server API revision 37) — 111 checks, 0 failed, 0 skipped.
The NUC prototype's 71 checks passed unchanged on this Mac before anything
was edited; on Linux (Debian 13, API revision 14) only those 71 have been run.

- adapter: phase / worker / review kept apart; blocked, working, review-ready,
  claimed, dead, no-handle, gates-failed, unknown; attention order; restricted
  masking; an absent ledger; reads leave ledger, backend state and inbox
  byte-identical;
- failed ledger read, hung state query cut off at its deadline, driver exit 3,
  escape sequences in every text field, stale display;
- **nothing dropped:** an unknown phase, a phase with escape bytes, a bad task
  name, a short line, a bad handle with an unknown delivery and a task listed
  twice are all rows under NEEDS ATTENTION with their reason; no state query
  for a bad handle; the slug of a task with an unread class is hidden;
- monitor on a pty: draws, `r`, `q`, terminal restored;
- layout on the private server: open twice (one session, same panes), **four
  opens at once (one session, three panes)**, adopt twice (no new session,
  orchestrator pane untouched, its program not restarted, focus kept),
  recreate only a closed monitor;
- navigation: two synthetic workers focused by exact session, window and block
  id; a gone session and a gone block give an error and start nothing; return
  to HQ; no session created, no ledger byte changed;
- **native actions**, as a script and run by the private server from its own
  config: return to HQ; pick with `task=` (exact session / block / window,
  pane focused); pick with no app (`rex.ui.pick` asked, `no_client`, terminal
  fallback with the monitor pane focused); pick on a task with no Rex session
  (fails with the reason); `pick --json` and `goto --json` shapes;
- `fleet-ctl.sh state` on a real `rex:` handle through `drivers/rex.sh`;
- a key in the monitor re-reads the ledger before it goes anywhere: a task
  closed since the last refresh is refused, a changed handle is the one used.

**Independent audit** (2026-12-11): `bin/codex-audit.sh` (gpt-6-astra, class
`internal`) over the whole branch against `origin/main`, re-run after every
round of fixes — 19 passes. Every finding was reproduced, fixed and
given a test before the next pass; none is open. The verdicts:

| Passes | Verdict | What was found |
| --- | --- | --- |
| 1 | fail / high | restricted slug in navigation and ledger-error text; open lock keyed by address spelling; monitor navigating by a remembered handle |
| 2–8 | fail / medium (5: high) | the open path: lock location, sessions left half-made, a cleanup of mine that could have killed a session that was not HQ's (pass 5 — replaced by "complete it on the next open", no kill at all), listings that were not complete inventories; plus unreadable inbox, display limit used for lookup, panes narrower than the table |
| 9–15 | concerns / low | one or two minor items each: closed left pane, PR reference bounds and "unknown" review, stale keypress, short panes, escape sequences (three rounds), adopted session named `lysten-hq`, terminal picker without a monitor pane |
| 16 | **pass** / low | no findings, on commit `db09eb9` |
| 17 | concerns / low | after the visual trial's picker change (a row with no Rex session asks again): the reopened list dropped the adapter's warning |
| 18 | concerns / low | the monitor's key drain could cut an escape sequence in two at a redraw |
| 19 | **pass** / low | no findings, on commit `9000cfe` (the code as it stands; only this README changed after it) |

The final pass is clean. It reviewed the code by reading and in-memory
probes; it did not run `hq/selftest.sh` or the Rex app (those are the 107
checks above and the app list below).

Audit trail: every pass's decision line is in
`~/.local/state/lysten-hq/audit/decisions.log`, with `passN/verdict.json` and
`codex.log` beside it and the context given to the reviewer in
`context-latest.md`. They were deliberately not appended to the shared
`~/.local/state/fleet-routing/decisions.log` while Phase C runs (integration
step 3a).

**Run against the real Rex app** (2026-12-11; isolated sessions only — an HQ
session `lysten-hq` and two `hq-test-*` sessions running `sleep`, a scratch
ledger; the real ledger, the orchestrator and its workers were not touched):

- config loaded: both actions listed by `rex actions`, both keys in `rex keymap`;
- `bin/hq.sh open` twice on the real server: one `lysten-hq` session, three
  panes, the monitor drawing the scratch fleet; rex workers read `working`
  with `FLEET_REX_BIN` unset (HQ's own setting, below);
- `lysten_hq_home` with HQ open returns the HQ session (with HQ closed it
  opens it first — added after these live checks, covered by the selftest
  on a private server); `lysten_hq_pick task=…` returns the exact session,
  window and block and focuses the pane;
- **Remote Control is off in the app**, so every session switch asked from a
  shell is refused, with Rex's own sentence: `bin/hq.sh goto` / `home`, and
  the actions when run with `rex -C … do`. HQ reports it and changes nothing;
- `rex do lysten_hq_pick` (no `task`) did not return within 12 s and Rex said
  it "may be waiting for someone to answer a prompt in a Rex app" — i.e. the
  app (1.0.1-preview.2) took the `rex.ui.pick` prompt instead of answering
  `unsupported`. Nobody was at the keyboard to see or answer it.

**Still needs a person at the Rex app** (not verified):

1. Open the palette, **Lysten HQ: Pick a Worker…** (or ctrl+shift+j): the list
   on screen — titles, second line, state at the right, filter.
2. Choose two workers from the list and **Return to HQ** (ctrl+shift+h): the
   app shows the exact session and pane each time. Expected to work with
   Remote Control off, because the app itself runs the action — unverified.
3. If you want `bin/hq.sh goto` / `home` and the monitor's row keys to switch
   the app too, turn on Remote Control (Settings, General). HQ never changes
   that setting. With it off, the monitor's keys still focus the right pane
   server-side and say the app did not switch.
4. `open --adopt` from the real orchestrator pane, twice: one orchestrator, no
   duplicate, pane sizes acceptable (ratios 45 / 38 are a first guess).
5. Monitor against the real ledger with two scratch tasks in different states;
   compare with `fleet-task.sh list` and `fleet-ctl.sh state`.
6. A background `bin/launch-worker.sh` dispatch while looking at HQ: the app
   must not switch sessions.
7. Rendering in the Rex terminal: colors, alternate screen, narrow pane.

Items 2–6 are LYS-805's live acceptance list; fixtures above are not a
substitute for it.

## Integration requirements (after Phase C)

1. Rebase on `main` (this branch is on `06c3d28`; `main` has since taken
   LYS-796 and more), then re-check every assumption below against the merged
   `fleet-task.sh`, `fleet-ctl.sh`, `drivers/rex.sh` and `fleet-watch.sh`, and
   run `hq/selftest.sh` again — its fixtures call the real `fleet-task.sh`
   (`claim`, `launched`, `phase`, `evidence`), so a changed command line or a
   new required flag shows there first.
2. **The Rex CLI on this Mac.** `rex` is not on PATH and the app is
   `/Applications/Rex.app`, not `Rex Beta.app`; `drivers/rex.sh` (which HQ's
   WORKER column goes through) looks for neither. For now HQ scopes the fix
   to itself: when `FLEET_REX_BIN` is unset, HQ's own `fleet-ctl.sh state`
   calls get `FLEET_REX_BIN=<the CLI HQ resolved>` in their environment
   (`hq_status.driver_env`). Nothing is exported, the driver is unchanged and
   an explicit `FLEET_REX_BIN` wins. Decide after Phase C whether the driver
   should learn the `Rex.app` path, then drop this.
3. Rex config: change the `dofile` path to the main checkout, remove the
   `LYSTEN_HQ_ENV` line, reload. Close the test sessions (`hq-test-one`,
   `hq-test-two`, and `lysten-hq` if you want a fresh one).
3a. **Audit trail.** Both Codex passes wrote their decision lines to
   `~/.local/state/lysten-hq/audit/decisions.log` (with `pass1/`, `pass2/`
   verdicts and logs beside it), not to the shared
   `~/.local/state/fleet-routing/decisions.log`, so nothing was appended to a
   file Phase C's acceptance may be reading. At integration, append those
   `audit` lines to the shared log (they are in its 14-field format) or
   re-run the audit normally, and note which.
4. Adopt the real orchestrator (`bin/hq.sh open --adopt` in its pane) only
   after LYS-795; until then use `bin/hq.sh open` (its own session) if at all.
5. Wire `hq/selftest.sh` into `gates.sh` or leave it manual — undecided;
   `gates.sh` is untouched (it syntax-checks `bin/hq.sh` only).
6. Live acceptance list above, then the PR. Human merge.

### Echo command center

LYS-805 asks for the local Echo HQ Rex configuration to be inspected for
reusable layout / action / picker patterns. **None was found on this Mac**:
there is no Rex config file (`~/.config/rex/init.lua` does not exist,
`REX_CONFIG` is unset, the server reports 0 actions and 0 bindings) and no
Lua file using the Rex API outside this worktree. Nothing was copied from
anywhere; the patterns here come from the Rex documentation (Custom Actions,
Custom UI, Lua API) and were checked against the installed build. If the Echo
configuration lives on another machine or account, point at it and the
comparison can still be done — UI structure only.

## Assumptions about Phase C to re-check after it merges

Written against `main` at `06c3d28`; not re-validated against the merged
Phase C code (deliberately — that is step 1 above). Each is something HQ
parses or relies on:

1. `fleet-task.sh list` prints a `#` header and tab-separated
   `task issue phase delivery owner handle`; it needs no `FLEET_ACTOR_KIND`
   and no owner, and creates nothing when the ledger is absent.
2. `fleet-task.sh show` prints `key=value` lines including `class tier harness
   provider model created updated pr retry`; times are `YYYY-MM-DDTHH:MM:SSZ`.
3. Phases are the seven in `hq_status.PHASES`, deliveries the four in
   `DELIVERIES`; a new value shows that row as `unknown` under NEEDS
   ATTENTION until the lists are updated (and REVIEW cannot be derived for it).
4. Lock notes arrive on stderr as `note: <task> lock: <text>` with `LEFTOVER` /
   `UNKNOWN` prefixes.
5. `fleet-ctl.sh state` prints one of working / blocked / done / dead, exit 3
   for unsupported, and stays read-only with no launch record needed.
6. Rex handles are `rex:<session-uuid>/<block-uuid>/<pid>[@unix://socket]`.
7. The inbox default path and marker names match `fleet-watch.sh`.
8. The ledger is local to the orchestrator's machine and lists only **open**
   tasks. If Phase C adds cross-machine ownership or identities (LYS-796), the
   OWNER data HQ carries (not displayed) and the "same machine" limit need a
   second look.
