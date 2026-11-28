# Grok Bot + Cursor cloud agents

Zach texts an ask from his phone. Grok Bot orchestrates: it picks the model
from `workflow.yaml`, launches a Cursor cloud agent, and does not implement
the task itself. The local fleet (`bin/launch-worker.sh` and `drivers/`) is
unchanged. There is no worktree and no multiplexer, so this path is not a
driver. `grokbot/workflow.yaml` is the source of truth.
`grokbot/cloud-worker-prompt.md` is appended to every implementer launch.
`grokbot/cloud-qa-prompt.md` is appended to every QA launch on Better Blend and
ABS. `grokbot/cloud-spec-template.md` is the spec Grok Bot posts on the Linear
issue and launches with.

## Day

Zach texts the ask. Grok Bot creates a Linear issue on the Lysten team with
the `agent-intake` label, in the client project from `workflow.yaml`. It
writes the spec (`skills/spec-writer`) with the spec-writer model below,
posts the spec and its assumptions as a comment, moves the issue to In
Progress, and launches the cloud worker at the routed model. It does not
wait for an approval.

If the ask cannot be specced (a required artifact is missing, or the ask
contradicts itself), Grok Bot does not launch. The issue goes to Backlog
with the `pending-artifact` label, and the comment says what is missing.

The agent branches `agent/{client}-{issue}-{slug}` from `main` (for example
`agent/betterblend-lys-742-read-roster`), runs `./gates.sh` (one fix retry),
pushes that branch, and opens a **draft** PR titled `LYS-742: ...` with a
`Fixes LYS-742` line in the body.

On most clients it then waits for CI. All green: it marks the PR ready for
review (`gh pr ready`) and stops. Still red after one fix retry: the PR stays a
draft.

On **Better Blend** and **ABS** only, the implementer does **not** mark the PR
ready. It stops after first CI has settled and says the QA agent is next. When
the implementer run ends, Grok Bot launches a Composer QA agent (`qa_agent` in
`workflow.yaml`) on the same repo and branch. That agent reads the PR diff and
the Linear definition of done, writes or extends Playwright tests, pushes to
the same branch, comments what it covered, waits for e2e CI, and runs
`gh pr ready` only when checks are green. Zach still runs Fable review and
merges himself; nothing in this kit launches Fable.

With Linear's GitHub integration on, the issue id links the PR, and the team's
PR automations move the issue to In Review and then Done on merge. Agents never
push `main`, merge, rebase a shared branch, force-push, or deploy. `.agent/` is
gitignored in the target repos, so the summary is the PR body and the agent's
final message. There is no `announce-done.sh`. The implementer run ending is
the signal for QA on enabled clients; the QA run ending is the signal that
tests are on the branch.

The worker retries `./gates.sh` once. If that is still red, Grok Bot
launches the next routing tier once, with the failure attached, and then
stops. For Tier A, or a diff that touches auth, data, payments, or
migrations, Grok Bot reads CI, moves the issue to In Review, and flags the
PR for external review (Zach's Fable agent — required before merge; not a
cloud-launched audit). The local Mac path still uses `bin/codex-audit.sh`
when dispatch runs there.

## Models

Cloud pins use **Grok and Composer only** so runs bill against weekly
included Cursor usage. Claude, GPT, and other third-party models bill to
extra usage credits from the first request (support ticket T-L35581,
2026-11-25).

Local pins live in `t3/t3.env`. Every driver gets the same pin.
`bin/codex-audit.sh` is the only place that sets an effort on the local
audit. A row marked assumption is a cloud stand-in; the local kit has no
slug to copy.

| Role | Local | Cloud | Why |
| --- | --- | --- | --- |
| Spec-writer | Opus session. No slug, no effort. | `grok-4.7`, `reasoning_effort: high` | Local is Opus session. Cloud uses Grok on included usage. |
| Close-out | Same Opus session. `bin/closeout.sh` is bash and has no model. | `grok-4.7`, `reasoning_effort: high` only if a judgment call is needed. Deleting the branch has no model. | Same cloud pin as spec-writer when judgment is needed. |
| T0 worker | pi, "a local model". No slug. | `composer-2.5` | Local pi has no slug. Composer on included usage. |
| T1 worker | pi, MiniMax or GLM or DeepSeek. No slug. | `composer-2.5` | Same cloud pin as T0. |
| T2 worker | `claudeAgent` / `claude-sonnet-5-5`. No effort. | `grok-4.7`, `reasoning_effort: medium` | Local stays Sonnet. Cloud Grok on included usage. |
| T3 worker | `claudeAgent` / `claude-opus-5-5`. No effort. | `grok-4.7`, `reasoning_effort: high` | Local stays Opus. Cloud Grok on included usage. |
| Tier A review | `bin/codex-audit.sh` / cross-vendor on the Mac. | **External** — Zach's Fable agent; not launched in the cloud pipeline. | Required before merge; `gpt-5.6-sol` cloud audit removed for billing. |
| Repo tier A/B/C | Review level, not a model. | No model of its own. | A floors the worker at T3 and requires external Fable review. B floors at T2; the diff digest is the spec-writer model (assumption: no W3-lite model is pinned). C can route down to T0. |

Escalation is one step, T0 → T1 → T2 → T3, then stop. A T3 that is still red
after its one gate retry is left for Zach.

## Evening

Weekdays at 5:30pm ET, Grok Bot sends a digest in suggested merge order.
Each item has the PR link, the preview link, CI status, what changed,
assumptions, pre-merge steps, and — for Tier A — a drafted client update.
It does not send that update, and it does not merge.

## After Zach merges

Zach merges the PR himself. Grok Bot then deletes the remote branch and
moves the Linear issue to Done if Linear has not. `bin/closeout.sh` is the local-worktree
teardown. A cloud run has no worktree, so that script is not used. The
post-merge check is `ci/agent-ci.yml` on `main`, when the repo has it.