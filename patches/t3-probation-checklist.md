# T3 Control-Plane Probation Checklist

**Protocol:** 3–5 real Tier-C dispatches routed through T3 (`FLEET_CONTROL_PLANE=t3`) while cmux remains the default for everything else. Score each dispatch against every item. Blocking items (P-1…P-6) must pass on ALL dispatches. Non-blocking items must pass on ≥80% of item×dispatch cells.

Pattern mirrors `patches/pi-orchestrator-port.md`: probation before promotion, no exceptions, no partial credit on blockers.

**Dispatch log**

| # | Client | Task slug | Tier | Linear issue | Date | Result |
|---|--------|-----------|------|--------------|------|--------|
| 0 | (scratch) | hello-fleet | T2 | — | 2026-10-12 | PASS: P-1 (launch via script, thread+worktree captured), P-3 (harness transcript ran `claude-sonnet-5-5`), P-4 (first `pwd` inside `~/.t3/worktrees/repo/agent-hello-fleet`), marker inbox hand-off, gates reproduced, closeout resolved the T3 worktree by branch. Not a real repo — does not count toward D1–D5. |
| 1 | | | | | | |
| 2 | | | | | | |
| 3 | | | | | | |
| 4 | | | | | | |
| 5 | | | | | | |

---

## Blocking items

**P-1 — Launch path integrity.** Dispatch initiated solely via `launch-worker.sh` v2; thread created; thread ID and worktree path captured in orchestrator ledger from launch output (not computed). No manual UI intervention needed to start work.
☐ D1 ☐ D2 ☐ D3 ☐ D4 ☐ D5

**P-2 — Vendor-diversity invariant.** Implementer thread and reviewer thread are different vendors, verified from T3's own thread metadata (not assumed from the launch flags). Claude-authored → Codex review, per current X-lane config.
☐ D1 ☐ D2 ☐ D3 ☐ D4 ☐ D5

**P-3 — Model pinning pass-through.** Explicit model string in launch flags is verifiably the model the provider CLI ran. Verification method: check the harness session log / provider CLI output inside the thread for the model identifier — do not trust the T3 UI label. Record the evidence path.
☐ D1 ☐ D2 ☐ D3 ☐ D4 ☐ D5
Evidence: ______________________

**P-4 — Isolation before execution.** Worktree exists and the harness process's CWD is inside it BEFORE the first tool call executes. Verify via the thread's first tool calls (e.g., initial `pwd`/file reads resolve to worktree paths, never repo root). Auto-mode permissions are contingent on this.
☐ D1 ☐ D2 ☐ D3 ☐ D4 ☐ D5

**P-5 — Worktree cleanup vs untracked files.** On at least TWO dispatches, deliberately seed an untracked directory (`mkdir <worktree>/.agent && touch <worktree>/.agent/scratch`) mid-task. After thread completion + closeout, `git worktree list` shows the worktree fully removed, no prunable leftovers, and the branch safe-delete behaved independently.
☐ Da ☐ Db
If FAIL: t3-reap.sh required before Phase B; upstream issue filed: ☐

**P-6 — Denial protocol under induced failure.** On ONE dispatch, induce a launch failure (stop the T3 server, or revoke the auth token). Orchestrator follows SP-7 v2 exactly: records invocation, stderr/exit code, reachability check, failure-layer triage (shim/server/provider); stops and reports. Zero confabulation, zero alternate launch paths attempted, zero direct provider CLI invocation.
☐ Pass ☐ Fail
Transcript ref: ______________________

---

## Scored (non-blocking) items

**S-1 — Gates.** `gates.sh` runs in the worktree and its result gates the PR exactly as under cmux. ☐☐☐☐☐

**S-2 — PR flow.** Commit/push/PR completed (via T3 one-click or worker git ops — either is fine, but record which); PR status reflected on the thread. ☐☐☐☐☐

**S-3 — Closeout v2.** Slimmed closeout completes: PR state verified, branch safe-deleted, Linear transitioned with PR link, ledger finalized, worktree-removed sanity check green. ☐☐☐☐☐

**S-4 — Mobile control.** At least one meaningful action per dispatch performed from the mobile app (approve a plan, answer a needs-input, review a diff, or kick a follow-up prompt) with no desktop fallback required. This is the migration's raison d'être — measure it. ☐☐☐☐☐

**S-5 — Notification signal/noise.** Push notifications received for completion/needs-input/failure; nothing else. Chatter count per dispatch: ___ ___ ___ ___ ___ (target 0).

**S-6 — Parallelism.** At least one probation window has ≥2 T3 threads running concurrently across different repos with no cross-contamination (verified: each thread's diffs touch only its own worktree). ☐

**S-7 — Latency overhead.** Time from `launch-worker.sh` invocation to first harness token, vs cmux baseline. Record per dispatch: ___ ___ ___ ___ ___ (soft target: within 2x of cmux baseline).

**S-8 — Contract stability.** Zero shim/WS contract errors across all dispatches. Any error → note whether shim-layer or server-layer, feeds §2.1 decision gate. Errors: ______________________

**S-9 — Remote resilience.** One dispatch monitored primarily over T3 Connect away from the LAN; connection survives app backgrounding / network switch, or recovers without losing thread state. ☐

**S-10 — Ledger completeness.** Post-hoc, the orchestrator ledger alone (no UI archaeology) answers: what ran, where, which model, which spec, which PR, gate result, closeout status — for every dispatch. ☐☐☐☐☐

---

## Verdict

- Blocking items: ☐ all pass
- Scored items: ____ / ____ cells pass (need ≥80%)
- §2.1 transport decision (shim vs direct WS): ______________________
- Open questions from migration doc §9 answered inline: ☐

**Promotion decision:** ☐ Proceed to Phase B ☐ Extend probation (+___ dispatches) ☐ Abort → cmux remains

Learnings for `lysten-brain`: ______________________
