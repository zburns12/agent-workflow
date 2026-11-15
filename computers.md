# Computers — the fleet's hosts

One section per machine that runs fleet work. Facts as of 2026-11-12; anything
not confirmed is `TBD`. Documentation only: nothing parses this file except
`bin/t3-bump.sh check`, which reads the `**SSH:**` lines to find remote hosts
for both its T3 and its herdr section (a host whose ssh is not
non-interactive-ready is skipped quietly).

## T3 pin and bump cadence

- **Pinned T3 version:** `t3@0.1.8` — `T3_VERSION` in `t3/t3.env`, the single
  source of truth. It follows the T3 Code desktop app on the MacBook, because
  that is the server dispatch talks to. `t3/ws-client.mjs` is verified against
  0.1.8 (orchestration protocol 2).
- **Weekly (habit, not scheduled — no cron/launchd job):** run
  `bin/t3-bump.sh check`. Exit 0 = pin matches the local server. Exit 1 = drift;
  the last line says which way. Then:
  1. `bin/t3-bump.sh to <version>` on a feature branch — rewrites the pin, runs
     `bin/t3-smoke.sh` against a scratch server of that version, restores the
     old pin on red.
  2. On green, the manual steps it prints: re-mint the token
     (`bin/t3-serve.sh token --store`), restart remote servers onto the new
     version, re-run `check`, commit on the branch, PR.
- Between bumps, `drivers/t3code.sh spawn` prints a loud `T3 VERSION DRIFT`
  warning (never a refusal) when the live server's version differs from the pin.

## herdr pin and how each host is held at it

- **Pinned herdr:** `0.9.5`, socket protocol `22`, plus a sha256 of
  `herdr api schema --json` — all three in `drivers/herdr.env`, the single
  source of truth (LYS-699). herdr has no pin of its own: `herdr update`
  replaces the binary and `[update] version_check` only controls the
  background check, so each host is held at the pin by how it is installed.
  **Not applied yet** — these are orchestrator steps after LYS-699 merges:
  - **MacBook (Homebrew):** `brew pin herdr` — `brew upgrade` then skips it.
    Unpin (`brew unpin herdr`) only for a deliberate bump.
  - **nuc (manual binary at `~/.local/bin/herdr`):** never run `herdr update`
    there; set `[update] version_check = false` in `~/.config/herdr/config.toml`
    so it stops offering one. A bump = replace the binary by hand
    (sha256-verified, as for 0.9.5).
  - Both hosts: herdr also refreshes its agent-DETECTION rules from
    herdr.dev on its own (`[update] manifest_check`, default on; the claude
    rules were `remote … claude.toml 2026.10.11.1` on 2026-11-12). That
    changes `state` behaviour without changing the binary. Consider
    `manifest_check = false` alongside the pin (LYS-700 decision).
  - Both hosts: `[session] resume_agents_on_restore` defaults to on — after a
    herdr server restart it resumes claude in restored panes with
    `claude --resume <id>`, WITHOUT the `--model` pin. Consider turning it
    off for fleet hosts (LYS-700 decision); the driver reads such a pane as
    `dead` either way.
- **Weekly:** the same `bin/t3-bump.sh check` covers herdr: pin vs the local
  binary (version, protocol, schema), `https://herdr.dev/latest.json`, and
  each remote host's `herdr --version`. Drift in either tool exits 1; the
  last line names which. To move the pin: install the new herdr locally,
  then `bin/t3-bump.sh herdr-to <version>` on a branch (re-pins from the
  installed binary, runs `bin/fleet-selftest.sh`, restores on red), then
  re-verify the state table in `drivers/herdr.sh` against upstream.
- Between bumps, `drivers/herdr.sh spawn` prints `HERDR VERSION DRIFT`
  (never a refusal) when the installed herdr differs from the pin.
## Rex pin and the server/CLI skew (LYS-725, LYS-727)

- **No version pin — a compatibility record.** `drivers/rex.env` holds a
  sha256 of the schemas of the server API methods the driver calls
  (`REX_API_SHA256`; `REX_API_METHODS` in `drivers/_contract.sh`) and
  `REX_MIN_STATUS_API_REVISION=7`, the lowest revision KNOWN to have
  `program_status` (an observed lower bound, not a proven minimum; below 7
  is unverified). The fingerprint and the presence of `program_status` are
  the check: `drivers/rex.sh spawn` warns loudly (`REX API DRIFT`,
  `REX SERVER HAS NO program_status`; never a refusal) and
  `bin/t3-bump.sh check` reports them as rex DRIFT.
- **The version is information.** Rex Beta.app updates itself about daily
  and has no release channel, so a version cannot be held; a warning that
  fired on every update (the old `REX CLI VERSION DRIFT`, LYS-727) was noise
  that shared a channel with real breaks. `REX_VERIFIED_VERSION` /
  `REX_VERIFIED_API_REVISION` only record the build the fingerprint was last
  taken on (`0.1.0-preview.18`, API revision 13). Revisit a version pin when
  Rex has a release channel.
- **The limit:** the fingerprint catches a method the driver calls being
  removed or its inputs changing. It does NOT catch a method that keeps its
  schema but behaves differently — that only shows in the self-test or a
  live dispatch.
- **The skew:** Rex Beta.app updates the CLI inside its bundle on its own, but
  the local server is a launchd job owned by the app and keeps running the
  build it started with until it is restarted. On 2026-11-13 the MacBook's
  server (0.0.1793047680-g2db882, API revision 7, started 2026-10-28) was
  older than its CLI (0.1.0-preview.18, API 13) — with the SAME API
  fingerprint (observed 2026-11-14). Status reporting WORKS on
  that server — it has `program_status`, and a live dispatch read `done`
  from it — so a restart is not required for `state`; it is RECOMMENDED, to
  clear the skew (Rex > Settings > Server, or quit and reopen Rex; this ends
  running sessions — do it between dispatches). Spawn and `check` say so in
  one `note:` line; it is never drift. Only a server that truly lacks the
  method (`REX SERVER HAS NO program_status`) limits `state` to working/dead.
- **Weekly:** `bin/t3-bump.sh check` covers Rex too (versions as notes;
  program_status and the fingerprint against the local server; skipped
  silently where no rex CLI exists). After a real API change: port
  `drivers/rex.sh` to the new schemas, then `bin/t3-bump.sh rex-refresh` on a
  branch (re-takes the fingerprint and the last-verified build from the
  running local server, self-test, restores on red).
- **Configured Rex hosts** (Rex's own host list, as of 2026-11-13; documented
  only, nothing here changes them): `forge` — reachable, API revision 10;
  `NUC` — connection refused.
- **Remote workers: not yet.** `FLEET_REX_SERVER` accepts only a local
  `unix://` socket; a host label or network address is refused ("remote Rex
  hosts are not supported yet (LYS-725 phase 2)") because the worktree is cut
  on the orchestrator's machine.

## MacBook

- **Role:** orchestrator host (interactive Claude Code, dispatch, review).
- **Tailscale:** `zachs-macbook-pro-2` · 100.71.75.126
- **SSH:** n/a — local host
- **OS:** macOS 27.0.1
- **CPU / RAM / disk:** Apple M5 Max, 18 cores · 128 GB · disk TBD
- **T3 server:** T3 Code desktop app, **0.1.8**, auto-updates. Network access
  OFF → binds `127.0.0.1:3773` (LYS-696). Tailnet access via Tailscale Serve
  `https://zachs-macbook-pro-2.tail9ae670.ts.net` → `127.0.0.1:3773`. iOS via
  T3 Connect (mobile only — dispatch never uses it). Data dir `~/.t3`.
- **Default `FLEET_BACKEND`:** `rex` when the orchestrator runs in a Rex
  terminal, else `cmux` when it runs in cmux, else `t3code`
  (`bin/launch-worker.sh` selects it from the environment). `herdr` only when
  set explicitly (`FLEET_BACKEND=herdr`).
- **Rex:** `Rex Beta.app`. The CLI is NOT on PATH outside a Rex terminal; it is
  `/Applications/Rex Beta.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex`
  (`drivers/rex.sh` finds it there; `FLEET_REX_BIN` overrides). Local server:
  `unix:///Users/zachburns/Library/Application%20Support/rex/server.sock`,
  a launchd job owned by the app — the fleet driver never starts, stops or
  restarts it. Fleet workers are Rex sessions labelled `{client}/{slug}` on
  this server, opened from the Mac or iOS app's session picker.
- **herdr:** **0.9.5** via Homebrew (`/opt/homebrew/bin/herdr`), protocol 22.
  Config `~/.config/herdr/config.toml`; Zach's own `default` session stays
  his — fleet dispatches use the named session `fleet`
  (`herdr session attach fleet`), whose headless server the driver starts on
  demand. Held at the pin with `brew pin herdr` (see above; not yet applied).
- **Other fleet tools:** cmux 0.65.2.
- **Measured concurrency ceiling:** TBD — filled from probation dispatches (LYS-700).

## nuc

- **Role:** TBD
- **Tailscale:** `nuc` · 100.110.37.9
- **SSH:** `zach@nuc`
- **OS:** Debian 13 (trixie), kernel 6.12
- **CPU / RAM / disk:** Intel i5-7260U, 4 cores · 31 GiB · 1.8 TB
- **T3 server:** `t3code.service` (service-managed), **0.1.8** — matches the
  pin. Upgraded after LYS-698 with `t3 update 0.1.8 --yes` over ssh, then
  `t3 up --no-lan --yes`: on this older install the update re-opened the
  LAN bind (`0.0.0.0:3773`), so LAN access is OFF again and it binds
  loopback `127.0.0.1:3773` only. Any future `t3 update` here must be
  followed by the same `t3 up --no-lan --yes` and a bind check
  (`ss -ltnp | grep 3773`). Pre-upgrade data backup:
  `~/.t3/userdata.bak-0.0.42`.
- **Default `FLEET_BACKEND`:** `t3code`
- **herdr:** **0.9.5**, user-level binary at `~/.local/bin/herdr`
  (manually installed, sha256-verified). Held at the pin by never running
  `herdr update` there plus `[update] version_check = false` (see above;
  not yet applied). The fleet driver runs on the orchestrator's host, not
  over `herdr --machine`; a dispatch on nuc is LYS-700's to try.
- **Other fleet tools:** node v24.21.0 (nvm), `claude` at `~/.local/bin`,
  `codex`, `rex` server. No Tailscale Serve.
- **Measured concurrency ceiling:** TBD — filled from probation dispatches (LYS-700).

## Not in the fleet

- **"forge / bench / hands"** (LYS-695 issues) are roles, not separate machines
  today; they all map onto the two hosts above.
- **ThinkPad** (named in the LYS-695 issue): TBD — not in the fleet.
