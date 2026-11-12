# Patch: cmux → T3 Code Control-Plane Migration

**Status:** Phase B applied 2026-10-12. **Phase C cancelled the same day:** Zach works in both apps, so cmux is a peer control plane, not a fallback. `launch-worker.sh` auto-selects from the environment; neither path is removed.
**Scope:** Control plane only. Linear intake, routing rubric, tier definitions, gates, and the vendor-diversity invariant are unchanged.
**Non-goals:** Bugbot integration (separate patch), pi lane migration (explicitly out of scope — see §6).

---

## 0. Summary

T3 Code replaces cmux as the fleet control plane: thread-per-task with native git worktree isolation, multi-provider harness support (Claude Code, Codex, Cursor agent, Grok Build, OpenCode), native mobile apps via T3 Connect, and one-click commit/push/PR. The orchestrator process, Linear intake (W5), tier routing, and quality gates survive intact. What changes is the dispatch mechanism, worktree ownership, and the notification surface.

**Invariant preserved:** implementer and reviewer must be from different vendors. T3 Code makes this easier to operate (both lanes visible in one surface) but the invariant is enforced by the orchestrator's routing, never by the tool.

---

## 1. Component mapping

| Fleet v2 (cmux era) | T3 Code era | Action |
|---|---|---|
| cmux workspaces | T3 threads (one thread = one task) | Replace |
| cmux workspace groups | T3 projects (one per repo) | Replace |
| `dispatch.sh` worktree creation | T3 native worktree-per-thread | Retire worktree logic (§3) |
| `launch-worker.sh` | `launch-worker.sh` v2 → creates T3 thread via WS contract | Port (§2) |
| `cmux-notify.sh` | T3 native thread status + mobile push | Retire (§4) |
| `announce-done.sh` | T3 thread state + PR status icon | Retire, keep Linear write-back (§4) |
| `closeout.sh` | Slimmed: Linear transition + branch safe-delete only | Modify (§3) |
| Orchestrator `CLAUDE.md` routing rubric | Unchanged content; dispatch verbs updated | Edit (§5) |
| Standing procedure 7 (denial protocol) | Reworded for threads | Edit (§5) |
| Buzz (future notification surface) | Deprioritized — T3 mobile covers it | Park |

Tier routing under T3:

- **T0/T1 (local/experimental via pi):** stays OUTSIDE T3. pi is not a supported harness. Do not shim it. (§6)
- **T2 (Sonnet) / T3 (Opus):** Claude Code provider in T3, model pinned per-thread (§2.3)
- **X (cross-vendor review):** Codex provider in T3
- **Future X-widening:** Grok Build is a supported provider; zero-cost option if a third reviewer vendor is ever wanted. Not in scope now.

---

## 2. `launch-worker.sh` v2 — the only permitted launch path

The standing rule survives verbatim: **workers are launched only via `launch-worker.sh`.** The orchestrator never creates threads directly through the UI, never invokes provider CLIs directly, and never claims a launch path is blocked without following the denial protocol.

### 2.1 Mechanism

T3 Code has no first-party CLI for thread creation yet (upstream issue #2921, open). Two viable transports, in preference order:

1. **`t3code-threads` shim** (github.com/kcosr/t3code-threads) — external CLI speaking the T3 WS contract. Pin to a specific commit SHA; it tracks an unstable upstream contract.
2. **Direct WS client** — thin Node script speaking `packages/contracts` types directly against `ws://<host>:3773`. More work, fewer moving parts. Preferred long-term if the shim proves flaky, since the contracts are typed and the repo is MIT (forkable).

Decision gate: try the shim first during probation. If it fails on >1 of the probation dispatches for shim-attributable reasons, switch to direct WS client before Phase B.

> **Resolved at Phase 0 (2026-08-24):** the shim never reached probation — it fails at the auth handshake against the pinned server (contract drift). The direct WS client (`t3/ws-client.mjs`) is the transport. See Phase 0 findings in §8.

### 2.2 Interface (unchanged from v1 where possible)

```
launch-worker.sh \
  --client <client> \
  --task-slug <slug> \
  --tier <T2|T3|X> \
  --spec <path-to-spec.md> \
  [--repo <repo>]            # defaults from client→repo map in orchestrator CLAUDE.md
  [--base <branch>]          # defaults to default branch
```

Internally resolves:

- `--tier T2` → provider `claude-code`, model pin `claude-sonnet-4-6`
- `--tier T3` → provider `claude-code`, model pin `claude-opus-4-8`
- `--tier X`  → provider `codex`, model pin per current X-lane config

Creates: T3 project (idempotent — reuse if exists), then thread with worktree flag set, injecting the spec as the opening prompt. Emits the thread ID and worktree path to stdout for the orchestrator's ledger.

### 2.3 Model pinning — HARD REQUIREMENT

T3 launches provider CLIs as subprocesses; per-thread model selection exists in the UI, but **pass-through of explicit model flags to the underlying CLI must be validated during probation** (probation item P-3). Explicit version strings are non-negotiable — this is the same regression protection as v1's `--model claude-opus-4-8`.

If pinning does not survive pass-through:
- Fork-and-patch is authorized (repo is MIT, TS monorepo). Patch the Claude Code / Codex adapters to accept a model override in the thread-create contract.
- Until patched, T3 dispatch for that tier is BLOCKED and work falls back to the cmux path. Do not launch unpinned.

### 2.4 Isolation and permissions

Worktree isolation precedes auto-mode, same as v1: `--dangerously-skip-permissions` (Claude Code) and Codex equivalents are only acceptable because the worker is confined to its worktree. Verify T3's worktree creation happens BEFORE the harness process starts (probation item P-4). If T3 ever launches the harness in the repo root and moves it after, that is a blocking defect.

---

## 3. Worktree ownership handoff

**Rule: exactly one owner per worktree.** T3-dispatched work → T3 owns creation AND removal. No dispatch.sh worktree logic runs for T3 threads.

### 3.1 Path convention

T3 manages its own worktree locations. The `~/code/.worktrees/{client}/{task-slug}` convention is retired for T3-dispatched work. The orchestrator's ledger records the T3-reported worktree path per thread instead of computing it. Any script that constructs worktree paths from convention must be found and updated (grep the phase2-kit for the literal path pattern).

### 3.2 The `.agent/` lesson — re-verify against T3

Known failure class from v1: untracked files (`.agent/`) caused `git worktree remove` to fail silently; fix was forced removal, with branch safe-delete kept independent. Probation item P-5 reproduces this deliberately against T3's cleanup: seed an untracked dir in the worktree, complete the thread, and verify T3 (or its cleanup path) removes the worktree fully. If T3 leaks worktrees on untracked files:

- Add a `t3-reap.sh` cron/manual sweep: `git worktree list --porcelain` per repo, force-remove worktrees whose T3 thread is settled/closed and whose branch is merged. Log every reap.
- File upstream; MIT fork-patch if it bites more than once.

### 3.3 `closeout.sh` v2 (slimmed)

Removed: worktree removal (T3's job), cmux workspace teardown.
Retained:
1. Verify PR merged/closed state (via `gh`).
2. Branch safe-delete — still independent of worktree state, same as v1.
3. Linear issue transition to done + closing comment with PR link.
4. Ledger entry finalization.
5. NEW: sanity check — confirm T3 reports the thread's worktree removed; if not, invoke `t3-reap.sh` for that entry and flag in the ledger.

---

## 4. Notifications and done-signaling

- `cmux-notify.sh` retired. T3 native push (mobile) + thread status covers workflow-semantic events. The v1 rule ("workflow-semantic events only, no chatter") carries over as a configuration stance: keep T3 notification settings scoped to thread completion / needs-input / failure.
- `announce-done.sh` retired as a notification tool. Its Linear write-back responsibility moves into `closeout.sh` v2 step 3. Nothing else announced anywhere.
- Buzz: parked indefinitely. Revisit only if T3 push proves unreliable or a client-facing notification surface is needed (different problem).

---

## 5. Doc and procedure updates (apply at Phase B cutover, not before)

### 5.1 `orchestrator/CLAUDE.md`

- Replace all cmux vocabulary: workspace → thread, workspace group → project.
- Dispatch verb: "create workspace and launch worker" → "invoke `launch-worker.sh` (which creates a T3 thread)".
- Add: "The orchestrator's record of a dispatch is the thread ID returned by launch-worker.sh. Worktree paths are read from the launch output, never computed."
- Routing rubric content unchanged.

### 5.2 Standing procedure 7 (denial protocol) — reworded

> When a dispatch is denied or a launch fails, the orchestrator MUST NOT confabulate a cause. It records: (a) the exact `launch-worker.sh` invocation, (b) full stderr/exit code, (c) T3 server reachability (`curl` the health endpoint / WS connect test), (d) whether the failure is shim-layer (t3code-threads), server-layer, or provider-layer. It then stops and reports. It never retries with a different launch path, never invokes a provider CLI directly, and never edits the spec to "work around" an unexplained denial.

The failure-layer triage in (d) is new — T3 introduces a transport layer that didn't exist under cmux, and misattributing shim failures to provider failures is the new doc-drift vector.

### 5.3 `AGENTS.md` (per-repo)

- No change to gates, Supabase migration rules, or worker-facing instructions. Workers should be unaware of the control plane.
- Verify each repo's `AGENTS.md` doesn't reference cmux paths or `~/code/.worktrees` conventions. Workers referencing their own worktree should use `git rev-parse --show-toplevel`, never a hardcoded convention.

### 5.4 `README.md` (fleet)

- Architecture diagram: control plane box relabeled, T3 Connect noted as the remote/mobile transport, Tailscale as fallback.

---

## 6. What explicitly does NOT move

- **pi lanes (T0/T1).** Not a supported T3 harness. They remain launched via the existing pi path, outside T3. This is consistent with the local-vs-hosted boundary (local/attended and experimental work doesn't need the mobile control surface anyway). Revisit only if OpenCode-with-local-backend is ever evaluated as a T1 replacement — separate experiment (W4), not part of this migration.
- **n8n.** Boundary unchanged: events, integrations, notifications, documents. Never near the git workflow, and now also never near the T3 WS API.
- **Linear intake (W5).** Unchanged end to end.
- **gates.sh.** Unchanged. Gates run in the worktree exactly as before; T3's quick-actions feature MAY be configured to expose `gates.sh` as a button for manual runs, but the orchestrator/worker contract does not depend on it.

---

## 7. Server configuration and security (prerequisite before Phase A)

The T3 server becomes programmatically drivable by the orchestrator, so its exposure is now attack surface. Alpha-era reviews flagged an unsecured web-server mode — assume nothing.

Required posture:

1. **Bind to Tailscale, never 0.0.0.0:** `npx t3 serve --host "$(tailscale ip -4)"` (or `--tailscale-serve` for TLS). Desktop-app-as-host is acceptable only with Network Access toggled deliberately and pairing links treated as credentials.
2. **Auth token always set:** `T3CODE_AUTH_TOKEN` from local secret store; required in launch-worker.sh's WS handshake. No token, no launch.
3. **T3 Connect (managed tunnel):** acceptable for the mobile app (it's the point of this migration), but the orchestrator's dispatch path uses the local/Tailscale endpoint, not the public tunnel. Two different trust levels, two different endpoints.
4. **Version pinning:** run a pinned release (`npx t3@<version>`), not `@latest`. Bump deliberately; the WS contract is not yet stable and a silent contract change breaks launch-worker.sh. Record the pinned version in the fleet README.
5. **State dir:** `T3CODE_STATE_DIR` on the M5 Max, included in whatever backup covers `~/.config` equivalents. Thread history is now operational memory.

---

## 8. Migration phases

**Phase 0 — Prep (no fleet impact)** — executed 2026-08-24, see `t3/` and Phase 0 findings below
- [x] Pin T3 version (`t3@0.0.33`, latest stable; recorded in `t3/t3.env` and README); server posture scripted in `bin/t3-serve.sh`.
  - [x] Confirmed by Zach 2026-08-24: mobile connects via T3 Connect; the `*:3773` bind was reviewed and is deliberate/acceptable; claude-code and codex provider instances are configured on the real server (finding 5 prerequisite satisfied).
    - **2026-11-12 — reversed (LYS-696):** the `*:3773` bind is no longer acceptable and is gone. Network access is off on the MacBook; the server binds `127.0.0.1:3773`; remote access is via Tailscale Serve. The 2026-08-24 line above is kept as the historical record.
- [x] Install/pin t3code-threads shim (v0.2.0, commit `be33d4d`, installed at `~/.local/bin/t3code-threads`) — **shim is broken against the pinned server** (see Phase 0 findings); smoke test rebuilt on the direct WS client (`bin/t3-smoke.sh`) and passing: pinned server + project + thread creation against a scratch repo, zero provider cost.
- [x] Write `launch-worker.sh` v2 behind a flag (`FLEET_CONTROL_PLANE=t3|cmux`, default cmux) — `bin/launch-worker.sh`. cmux path verified (delegates to dispatch.sh, v1 semantics unchanged); t3 path verified live: thread created, model pinned per tier, T3-created worktree on the right branch/base, worktree path read back from the shell snapshot (never computed), SP-7 failure-layer triage (transport/server/provider) exercised on real failures.

**Phase 0 findings (2026-08-24)**

1. **§2.1 decision gate: answered — direct WS client.** The shim never reaches probation: its auth bootstrap POSTs `/api/auth/ws-token`, which upstream renamed to `/api/auth/websocket-ticket` (and `wsToken` → `wsTicket` on the WS URL), so every shim command fails at handshake against both `t3@0.0.33` and the desktop Alpha build. `t3/ws-client.mjs` speaks the contract directly and is the dispatch transport. The shim stays installed/pinned only so `t3-smoke.sh` can flag if a future release starts working again.
2. **Worktree isolation is native and pre-execution.** `thread.turn.start` accepts `bootstrap.prepareWorktree {projectCwd, baseBranch, branch, startFromOrigin}` — the server creates the worktree (with `startFromOrigin` matching dispatch.sh's origin-based cut) BEFORE the provider harness starts. Verified live: when the provider errored at session start, the worktree already existed. Strong prior for P-4; still verify on real dispatches. (The shim, had it worked, hardcodes `worktreePath: null` — another reason it lost the gate.)
3. **§7 corrections (verified against upstream source + live server):** `T3CODE_AUTH_TOKEN` and `T3CODE_STATE_DIR` do not exist. Real mechanisms: bearer tokens minted via `t3 auth session issue --token-only` (30-day scoped session; the shim/ws-client read it from `T3CODE_THREADS_TOKEN`), state dir via `--base-dir` / `T3CODE_HOME`. `--host` and `--tailscale-serve` exist as assumed.
4. **Model pinning is recorded per-thread server-side** (`modelSelection {instanceId, model}` persisted on the thread and echoed in snapshots). Whether the provider CLI actually runs that model is still P-3 — verify from harness logs during probation.
5. **Provider instances are server-configured, not auto-detected.** A fresh `t3 serve` has none: turns fail with "unknown provider instance 'claude-code'". Before Phase A, configure the claude-code and codex instances on the real server and confirm the instance slugs `launch-worker.sh` pins (`t3/t3.env`) match.
6. **Readiness probe gotcha:** the SPA catch-all answers 200 on every GET path before the API router mounts — health checks must probe `/api/auth/session`, not `/`.

**Phase A — Probation (parallel running)**
- [ ] Run 3–5 real Tier-C dispatches through T3 (`FLEET_CONTROL_PLANE=t3`), scored against `t3-probation-checklist.md`.
- [ ] cmux remains default for all other work. No doc changes yet.
- [ ] Exit criteria: all blocking items (P-1…P-6) pass; ≥80% of scored items pass overall; zero invariant violations.

**Phase B — Cutover** — applied 2026-10-12 (branch `feat/t3-cutover`)
- [x] Flip default: `FLEET_CONTROL_PLANE=t3`.
- [x] Apply §5 doc updates in one commit (orchestrator CLAUDE.md, SP-7 as standing procedure 7, dispatch skill, README).
- [x] Notify retirement: `announce-done.sh` now writes a marker file to `orchestrator/inbox/` (ported from the fleet-starter-kit edition that ran clean on a second machine); `cmux-notify.sh` is no longer referenced by the T3 path.
- [ ] closeout.sh v2 (slimmed) — deferred; v1 still works because T3 worktrees are ordinary git worktrees. Revisit if P-5 shows a cleanup gap.
- [x] cmux path retained — first as fallback, then (same day) promoted back to a peer control plane; see Phase C.

**Phase B findings (2026-10-12)**

1. **Pin bumped 0.0.33 → 0.0.45** to match the desktop Alpha app that actually hosts the server (and npm `latest` the same day). `bin/t3-smoke.sh` passes unchanged at 0.0.45; `/api/auth/websocket-ticket` and the orchestration RPC tags survived the gap. The orchestrator targets the desktop app's server on 127.0.0.1:3773, not a separately run `t3 serve` — that is where the mobile app and provider instances already live.
2. **Provider instance renamed:** `claude-code` → `claudeAgent`. Model pins moved to `claude-sonnet-5-5` (T2) / `claude-opus-5-5` (T3) / `gpt-6-astra` (X). Pins now carry a comment with the probe command to re-check them.
3. **Token:** minted with `t3 auth session issue --base-dir ~/.t3` (the desktop app's data dir), stored in the macOS keychain as `fleet-t3-token`; `t3/t3.env` reads it when `T3CODE_THREADS_TOKEN` is unset. 30-day TTL.
4. **Spec staging:** T3 creates the worktree at launch, so specs are staged at `orchestrator/specs/{client}--{slug}.md` and copied into `{worktree}/.agent/SPEC.md` after launch.

**Phase C — Decommission** — CANCELLED 2026-10-12
- Zach uses cmux and T3 Code interchangeably and wants identical functionality in both. The cmux path stays in `launch-worker.sh`; `announce-done.sh` serves both (marker file always, cmux wake-up when registered); the dispatch skill documents both as peer paths. Control plane is detected from the environment (`CMUX_WORKSPACE_ID` → cmux, `__CFBundleIdentifier=com.t3tools.t3code` → t3), explicit `FLEET_CONTROL_PLANE` wins.
- The one asymmetry: pi (T0/T1) lanes only exist in cmux. On the t3 path, pi tasks still go through cmux.

**Rollback:** at any point in A or B, `FLEET_CONTROL_PLANE=cmux` restores the v1 path with zero doc dependency (docs only change at B, and B's doc commit is a single revert).

---

## 9. Open questions (resolve during probation, answer inline here)

1. Does per-thread model pinning pass through to the provider CLI? (P-3) → _pin is persisted per-thread server-side (Phase 0); CLI pass-through still unverified — check harness logs during probation_
2. Does T3 worktree cleanup survive untracked files? (P-5) → _____
3. Shim vs direct WS client — which does Phase B use? (§2.1 decision gate) → **direct WS client (`t3/ws-client.mjs`)** — shim v0.2.0 cannot complete its auth handshake against `t3@0.0.33` (ws-token → websocket-ticket rename); decided at Phase 0, see findings above
4. Does T3's "settle" / inbox flow map usefully onto ledger finalization, or is it UI-only? → _____
5. Quick-action for `gates.sh` per project — worth configuring, or noise? → _____
