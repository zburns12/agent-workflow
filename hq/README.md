# Lysten HQ — Rex command center (R1)

LYS-804 (parent), LYS-805 (this release). **Status: prototype, built and
tested on the Debian NUC while Phase C was still in progress. Not accepted;
LYS-805 stays blocked on Phase C (LYS-795) and needs the macOS checks below.**

HQ is a presentation and navigation layer over the existing fleet:

- a **read-only status adapter** over the task ledger and the driver contract,
- a **terminal fleet monitor** that is also the **worker picker**,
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

### What the monitor shows

| Column | Source | Meaning |
| --- | --- | --- |
| PHASE | ledger (`fleet-task.sh list`) | workflow phase: dispatched, verifying, follow-up, in-review, merged |
| WORKER | backend (`fleet-ctl.sh state`) | live state: working, blocked, done, dead — or `no-handle`, `unsupported`, `unknown` when there is no usable answer |
| REVIEW | derived | `ready` (in-review with a PR), `no-pr`, `claimed` (worker says done, not yet verified), `gates-failed`, `verifying`, `merged` |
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
- a task with no handle is `no-handle`; a worker whose session is gone is `dead`.

Display text is validated against the ledger's own shapes and reduced to
printable ASCII; worker text (screens, summaries, marker bodies, stderr) is
never read. A `restricted` task shows `client/(restricted)` and its issue id,
not its slug (`HQ_SHOW_RESTRICTED=1` shows it). The client column is the
ledger's client slug — already the short alias used in `routing/classes.tsv`.

## Install

Nothing to build. Requirements: this kit checkout, `python3` (3.8+, standard
library only) and the Rex CLI the fleet driver already uses.

Optional native actions — add one line to your Rex config
(`~/.config/rex/init.lua`, or the file `REX_CONFIG` names) and reload it:

```lua
dofile(os.getenv("HOME") .. "/code/agent-workflow/hq/init.lua")
```

That defines `lysten_hq_home` (return to HQ) and `lysten_hq_pick` (return to
HQ with focus on the monitor, where one key picks a worker). They appear in
the command palette; bind keys in your own config, e.g.
`rex.bind("ctrl+shift+h", "lysten_hq_home")`. The file binds nothing itself.

## Configuration

| Variable | Default | Purpose |
| --- | --- | --- |
| `HQ_INTERVAL` | 15 | seconds between monitor refreshes, 5–600 |
| `HQ_STATE_TIMEOUT` | 5 | deadline of one worker state query, 1–60 s |
| `HQ_REX_BIN` | `FLEET_REX_BIN`, else `rex` on PATH, else the Rex Beta.app bundle | the Rex CLI HQ runs |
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

`bin/hq.sh status --json` is the seam. A future native Rex block replaces
`hq_view.py` (and can read the same JSON); the adapter does not change.

The adapter runs exactly three kit commands: `fleet-task.sh list`,
`fleet-task.sh show <task>` and `fleet-ctl.sh state <handle>` (each in its own
process group with a deadline, at most four at a time, at most 200 tasks). It
also checks whether a completion marker *exists* in the inbox — the same
`{client}--{slug}.finished` / `.gates-failed` names `fleet-watch.sh` uses —
and never opens or removes one.

### Rex mechanisms used (verified on server API revision 14, Linux)

| Need | Mechanism | Verified |
| --- | --- | --- |
| find sessions / panes | `rex ls --json`, `rex block ls -s SESSION --json` (exit 3 = gone) | yes |
| layout | `rex new LABEL --window`, `rex split --split --ratio --label --focus=false`, `rex block rename` | yes |
| focus a pane in its session | `rex focus -s SESSION BLOCK` (`session.focus_block`) | yes |
| switch the app to a session | client action `session.select session_id= window_id=` via `rex -C CLIENT do` | **argv only** — needs a Rex app; the action is in the Mac app's action list (Rex 1.0.1-preview.2) |
| native actions | `rex.action{name,title,run}`, `rex.call`, `rex.client.queue`, `rex.bind` in `init.lua` | defined, loaded and run; the `session.select` hand-off to an app is not |
| native list picker | none: this build has no Lua picker/menu API | the app's own `session.switch` ("Change Session…") lists every session but is not attention-ordered |

So "native worker picker" in R1 is: a native action that brings you to the
monitor pane, where the attention-ordered list takes one key. Client actions
need the app's **Remote Control** setting (off by default); when it refuses,
HQ prints Rex's message and changes nothing else.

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
- **Two `open` at the same instant** can each create a monitor pane (there is
  no lock). Close the extra pane.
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

**Passed on Linux** (Debian 13, Python 3.13, Rex build 0.0.1794706150, server
API revision 14) — 71 checks:

- adapter: phase / worker / review kept apart; blocked, working, review-ready,
  claimed, dead, no-handle, gates-failed, unknown; attention order; restricted
  masking; an absent ledger; reads leave ledger, backend state and inbox
  byte-identical;
- failed ledger read, hung state query cut off at its deadline, driver exit 3,
  malformed lines, escape sequences in every text field, stale display;
- monitor on a pty: draws, `r`, `q`, terminal restored;
- layout on the private server: open twice (one session, same panes), adopt
  twice (no new session, orchestrator pane untouched, its program not
  restarted, focus kept), recreate only a closed monitor;
- navigation: two synthetic workers focused by exact session, window and block
  id; a gone session and a gone block give an error and start nothing; return
  to HQ; no session created, no ledger byte changed; `init.lua` finds HQ;
- `fleet-ctl.sh state` on a real `rex:` handle through `drivers/rex.sh`.

In those tests the client action is intercepted (there is no Rex app on a
private server), so they prove *what HQ asks for*, not what the app does.

**Needs live macOS verification** (nothing below was run):

1. `hq/selftest.sh` on the Mac: bash 3.2, the system `python3`, the Rex
   Beta.app CLI (API revision 24+). The private-server part needs the socket
   path under `$TMPDIR` to stay under macOS's 104-byte limit.
2. `session.select` really switches the app, with Remote Control on, and what
   Rex says when it is off. `goto` twice and `home`, watching the exact target.
3. `lysten_hq_home` / `lysten_hq_pick` from the palette and from a key: does a
   Lua action's `rex.client.queue` need Remote Control too?
4. `open --adopt` from the real orchestrator pane, twice: one orchestrator, no
   duplicate, pane sizes acceptable (ratios 45 / 38 are a first guess).
5. Monitor against the real ledger with two scratch tasks in different states;
   compare with `fleet-task.sh list` and `fleet-ctl.sh state`.
6. A background `bin/launch-worker.sh` dispatch while looking at HQ: the app
   must not switch sessions.
7. Rendering in the Rex terminal: colors, alternate screen, narrow pane.

Items 2–6 are LYS-805's live acceptance list; fixtures above are not a
substitute for it.

## Assumptions about Phase C to re-check after it merges

Written against `main` at `06c3d28`. Each is something HQ parses or relies on:

1. `fleet-task.sh list` prints a `#` header and tab-separated
   `task issue phase delivery owner handle`; it needs no `FLEET_ACTOR_KIND`
   and no owner, and creates nothing when the ledger is absent.
2. `fleet-task.sh show` prints `key=value` lines including `class tier harness
   provider model created updated pr retry`; times are `YYYY-MM-DDTHH:MM:SSZ`.
3. Phases are the seven in `hq_status.PHASES`, deliveries the four in
   `DELIVERIES`; a new value makes that row "unexpected shape" (reported, not
   shown) until the lists are updated.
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
