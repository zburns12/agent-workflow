# Computers — the fleet's hosts

One section per machine that runs fleet work. Facts as of 2026-11-12; anything
not confirmed is `TBD`. Documentation only: nothing parses this file except
`bin/t3-bump.sh check`, which reads the `**SSH:**` lines to find remote hosts
(a host whose ssh is not non-interactive-ready is skipped quietly).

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
- **Default `FLEET_BACKEND`:** `cmux` when the orchestrator runs in cmux,
  else `t3code` (`bin/launch-worker.sh` selects it from the environment).
- **Other fleet tools:** cmux 0.65.2, herdr 0.7.3.
- **Measured concurrency ceiling:** TBD — filled from probation dispatches (LYS-700).

## nuc

- **Role:** TBD
- **Tailscale:** `nuc` · 100.110.37.9
- **SSH:** `zach@nuc`
- **OS:** Debian 13 (trixie), kernel 6.12
- **CPU / RAM / disk:** Intel i5-7260U, 4 cores · 31 GiB · 1.8 TB
- **T3 server:** `t3code.service` (service-managed), currently running
  **0.0.42** from `~/.t3/runtime/versions/0.0.42/`, binds `127.0.0.1:3773`.
  Versions 0.0.44, 0.0.45, 0.1.2, 0.1.6 and 0.1.8 are already downloaded under
  `~/.t3/runtime/versions/`. **Needs a restart onto 0.1.8** to match the pin —
  an orchestrator/Zach step after this pin lands, not a worker's.
- **Default `FLEET_BACKEND`:** `t3code`
- **Other fleet tools:** node v24.21.0 (nvm), `claude` at `~/.local/bin`,
  `codex`, `rex` server. No herdr, no Tailscale Serve.
- **Measured concurrency ceiling:** TBD — filled from probation dispatches (LYS-700).

## Not in the fleet

- **"forge / bench / hands"** (LYS-695 issues) are roles, not separate machines
  today; they all map onto the two hosts above.
- **ThinkPad** (named in the LYS-695 issue): TBD — not in the fleet.
