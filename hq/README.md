# Lysten HQ — Rex command center (R1)

LYS-804 (parent), LYS-805 (this release). **Status: integrated on
2026-12-11 after Phase C was accepted: rebased on `main` (with LYS-816),
gates and the independent audit run on the result, live acceptance run
against the real Rex app (see "Live acceptance" below). What is left after
the merge is the config path, listed under "After the merge".**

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
overwritten. `~/.config/rex/init.lua` in its final form:

```lua
dofile(os.getenv("HOME") .. "/code/agent-workflow/hq/init.lua")
rex.bind("ctrl+shift+h", "lysten_hq_home")
rex.bind("ctrl+shift+j", "lysten_hq_pick")
```

Loaded with `rex config reload` (the server re-reads the file; it does not
restart — same process, every session intact). `rex keymap` lists both keys
with no problem; neither key is a Rex for Mac default or was bound in the
config layer. They are now taken before the terminal sees them, so a program
that used ctrl+shift+h / j in a pane no longer gets them.

- **Path.** The kit's main checkout. (During development it pointed at the
  `agent-workflow-hq` worktree.) `LYSTEN_HQ_KIT=/abs/path` in the Rex
  server's environment overrides where the actions look for `bin/hq.sh`.
- **`LYSTEN_HQ_ENV`** is optional and for tests only: a global table of
  environment variables for the actions' `bin/hq.sh`, set before the
  `dofile` line (the visual trial used it to show a scratch ledger). The
  operational config does not set it, so HQ reads the real fleet ledger.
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
sentence; nothing is ever started. With no open task the list shows a
single "No open tasks" row; choosing it does nothing.

## Configuration

| Variable | Default | Purpose |
| --- | --- | --- |
| `HQ_INTERVAL` | 15 | seconds between monitor refreshes, 5–600 |
| `HQ_STATE_TIMEOUT` | 5 | deadline of one worker state query, 1–60 s |
| `HQ_REX_BIN` | the kit's rule: `FLEET_REX_BIN`, else `rex` on PATH, else the CLI a Rex app installed (the per-user server install, `Rex.app`, `Rex Beta.app`) | the Rex CLI HQ runs |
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

Verified on the NUC (Linux, server API revision 14) and on this Mac. The Mac's
running server and the `rex` a Rex terminal has on PATH are 0.1.0-preview.25,
API revision 24 (the per-user server install); the CLI inside `Rex.app` is
1.0.2-preview.2, API revision 37; the connected app reports 1.0.1-preview.2.
"Private server" = `hq/selftest.sh`; "app" = needs the real Rex app (see
"Live acceptance" for what was run there).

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
`--restore=false`) that it starts and stops. `gates.sh` runs it (and compiles
`hq/*.py`) after the fleet self-test; its Rex part is skipped, and says so,
on a machine where the kit finds no Rex CLI.

**Passed on macOS** (Darwin 27, bash 3.2.57, Python 3.15, Rex
0.1.0-preview.25, API revision 24) — 113 checks, 0 failed, 0 skipped, with
`rex` on PATH and without it.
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
round of fixes — 22 passes. Every finding was reproduced, fixed and
given a test before the next pass; none is open. The verdicts:

| Passes | Verdict | What was found |
| --- | --- | --- |
| 1 | fail / high | restricted slug in navigation and ledger-error text; open lock keyed by address spelling; monitor navigating by a remembered handle |
| 2–8 | fail / medium (5: high) | the open path: lock location, sessions left half-made, a cleanup of mine that could have killed a session that was not HQ's (pass 5 — replaced by "complete it on the next open", no kill at all), listings that were not complete inventories; plus unreadable inbox, display limit used for lookup, panes narrower than the table |
| 9–15 | concerns / low | one or two minor items each: closed left pane, PR reference bounds and "unknown" review, stale keypress, short panes, escape sequences (three rounds), adopted session named `lysten-hq`, terminal picker without a monitor pane |
| 16 | **pass** / low | no findings, on commit `db09eb9` |
| 17 | concerns / low | after the visual trial's picker change (a row with no Rex session asks again): the reopened list dropped the adapter's warning |
| 18 | concerns / low | the monitor's key drain could cut an escape sequence in two at a redraw |
| 19 | **pass** / low | no findings, on commit `9000cfe` |
| 20 | fail / medium | at integration, after the rebase, `home --open` and the shared Rex CLI rule: `open --adopt` refused a real Rex pane, which has `REX_BLOCK` and no `REX_SESSION` (the live adoption had hit the same thing minutes earlier) |
| 21 | concerns / low | the self-test looked for the Rex CLI by its own older list and would skip its Rex part where the kit's rule finds one |
| 22 | **pass** / low | no findings, on commit `18554b5` (the code as it stands; only this README changed after it), after full gates on the same commit |

The passes review the code by reading and in-memory probes; they do not run
`hq/selftest.sh` or the Rex app (those are the checks above and the live
acceptance below).

Audit trail: passes 1–19 wrote their decision lines to
`~/.local/state/lysten-hq/audit/decisions.log` (with `passN/verdict.json` and
`codex.log` beside it), kept out of the shared log while Phase C's acceptance
was reading it. Passes 20 onwards wrote to the shared
`~/.local/state/fleet-routing/decisions.log` in the normal way; the earlier
lines stay where they are, and the pull request names both places.

## Live acceptance (2026-12-11, the real Rex app and the real fleet ledger)

Run by the orchestrator in its own Rex pane on this Mac (server
0.1.0-preview.25, app 1.0.1-preview.2), with two throwaway worker tasks on
`lystening/fleet-sandbox` (`fleet/hq-scratch-a`, `fleet/hq-scratch-b`; both
discarded afterwards). Outputs are kept outside the repository in
`archive/fleet/lys-805-acceptance/`. "Zach" = seen by Zach in the app;
everything else was read from the server, the ledger and the backend.

| LYS-805 case | Result | How |
| --- | --- | --- |
| Open / reopen twice, one orchestrator, no duplicate workers | pass, live | `open --adopt` twice and a plain `open` in the orchestrator's pane: one session, three panes, the orchestrator pane untouched and still focused. The first try failed (no `REX_SESSION` in a real pane) and was fixed, with a test |
| Two scratch tasks in different states, display against ledger and backend | pass, live | scratch-a `done` with a finished marker shown under REVIEW as `claimed`; scratch-b `working` under WORKING; `fleet-task.sh list` and `fleet-ctl.sh state` said the same. scratch-b stopped by itself a little later (its long wait was refused by its own harness) and then read `done`, which the monitor also showed |
| Blocked, review-ready, missing, stale | missing: pass, live. The rest: **fixtures only** | live: scratch-b's worker killed, row moved to NEEDS ATTENTION as `dead` / `no live worker`, and `goto` on it errored and started nothing. `blocked`, `ready` (in-review with a PR) and the stale display were not produced live; they are the self-test's fixtures |
| Select two workers and return to HQ | pass, live (Zach) | ctrl+shift+j list, pick each worker in turn, ctrl+shift+h back: the app showed the right session each time; no session or worker was created (session count unchanged) |
| Background launch focus | pass, live (Zach) | two `bin/launch-worker.sh` dispatches while Zach looked at HQ: the app stayed on HQ; server side the focused pane was unchanged |
| Restart the monitor without touching the ledger or running tasks | pass, live | `q` in the monitor, `bin/hq.sh open`: only the monitor pane was recreated, the ledger files' digest was identical before and after, worker states unchanged |
| No secret, model call, approval or control action | by design and review | the adapter runs three read-only kit commands; the audit passes above looked for the opposite and found none. Not something a live run can prove |
| Native picker rendering, monitor rendering | pass, live (Zach) | list, second lines and filter looked right; colors and columns in the monitor pane looked right |

Known and accepted: **Remote Control is off in the app**, so a switch asked
from a shell (`bin/hq.sh goto` / `home`, the monitor's row keys) focuses the
right pane on the server and says the app did not switch. Zach saw exactly
that for a row key. The two native actions do switch the app, because the app
runs them itself. Turning Remote Control on (Settings, General) makes the
shell paths switch too; HQ never changes that setting.

## After the merge

1. `~/.config/rex/init.lua`: point the `dofile` line at the main checkout
   (`/code/agent-workflow/hq/init.lua`), `rex config reload`.
2. Restart the monitor pane from the main checkout (`q`, then
   `~/code/agent-workflow/bin/hq.sh open --adopt` in the orchestrator pane),
   so nothing runs from the development worktree, then remove the worktree.
3. Check both actions and both keys once more against the main checkout.

## Echo command center

LYS-805 asks for the local Echo HQ Rex configuration to be inspected for
reusable layout / action / picker patterns. **None was found on this Mac**:
there is no Rex config file (`~/.config/rex/init.lua` does not exist,
`REX_CONFIG` is unset, the server reports 0 actions and 0 bindings) and no
Lua file using the Rex API outside this worktree. Nothing was copied from
anywhere; the patterns here come from the Rex documentation (Custom Actions,
Custom UI, Lua API) and were checked against the installed build. If the Echo
configuration lives on another machine or account, point at it and the
comparison can still be done — UI structure only.

## Assumptions about the kit, re-checked on 2026-12-11

Written against `main` at `06c3d28`, re-checked after the rebase on `372ac6a`
(Phase C and LYS-816 merged) by reading the merged scripts and by the
self-test, whose fixtures call the real `fleet-task.sh`. All eight hold. Each
is something HQ parses or relies on:

1. `fleet-task.sh list` prints a `#` header and tab-separated
   `task issue phase delivery owner handle`; it needs no `FLEET_ACTOR_KIND`
   and no owner, and creates nothing when the ledger is absent.
2. `fleet-task.sh show` prints `key=value` lines including `class tier harness
   provider model created updated pr retry`; times are `YYYY-MM-DDTHH:MM:SSZ`.
3. Phases are the seven in `hq_status.PHASES`, deliveries the four in
   `DELIVERIES` (identical tuples in `fleet-task.sh`); a new value shows that
   row as `unknown` under NEEDS ATTENTION until the lists are updated.
4. Lock notes arrive on stderr as `note: <task> lock: <text>` with `LEFTOVER` /
   `UNKNOWN` prefixes.
5. `fleet-ctl.sh state` prints one of working / blocked / done / dead, exit 3
   for unsupported, and stays read-only with no launch record needed.
6. Rex handles are `rex:<session-uuid>/<block-uuid>/<pid>[@unix://socket]`.
7. The inbox default path and marker names match `fleet-watch.sh`.
8. The ledger is local to the orchestrator's machine and lists only **open**
   tasks. LYS-796 added identities, not cross-machine ownership; the owner
   field is still a Rex block id that HQ carries and does not display.
