# Grok Bot + Cursor cloud agents

Zach texts an ask from his phone. Grok Bot orchestrates: it picks the model
from `workflow.yaml`, launches a Cursor cloud agent, and does not implement
the task itself. The local fleet (`bin/launch-worker.sh` and `drivers/`) is
unchanged. There is no worktree and no multiplexer, so this path is not a
driver. `grokbot/workflow.yaml` is the source of truth.
`grokbot/cloud-worker-prompt.md` is appended to every cloud-agent launch.
`grokbot/cloud-spec-template.md` is the spec Grok Bot posts on the Linear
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
`Fixes LYS-742` line in the body. It then waits for CI. All green: it marks
the PR ready for review (`gh pr ready`) and stops. Still red after one fix
retry: the PR stays a draft. With Linear's GitHub integration on, the issue
id links the PR, and the team's PR automations move the issue to In Review
and then Done on merge. It never pushes `main`, merges, rebases a shared
branch, force-pushes, or deploys. `.agent/` is
gitignored in the target repos, so the summary is the PR body and the
agent's final message. There is no `announce-done.sh`. The run ending is
the signal.

The worker retries `./gates.sh` once. If that is still red, Grok Bot
launches the next routing tier once, with the failure attached, and then
stops. For Tier A, or a diff that touches auth, data, payments, or
migrations, Grok Bot launches the audit model on the PR diff (the local
`codex-audit` pass, different vendor from the implementer), checks the
verdict, reads CI, and moves the issue to In Review.

## Models

Local pins live in `t3/t3.env`. Every driver gets the same pin.
`bin/codex-audit.sh` is the only place that sets an effort. A row marked
assumption is a cloud stand-in; the local kit has no slug to copy.

| Role | Local | Cloud | Why |
| --- | --- | --- | --- |
| Spec-writer | Opus session. No slug, no effort. | `claude-opus-5-5`, no effort | Assumption. The session is described as Opus. `claude-opus-5-5` is the only Opus pin in the kit (the T3 worker). |
| Close-out | Same Opus session. `bin/closeout.sh` is bash and has no model. | `claude-opus-5-5` only if a judgment call is needed. Deleting the branch has no model. | Assumption. Same slug as the spec-writer. |
| T0 worker | pi, "a local model". No slug. | `claude-haiku-5-5` | Assumption. Nothing in the kit names the pi model. Haiku is the smallest launchable id. |
| T1 worker | pi, MiniMax or GLM or DeepSeek. No slug. | `composer-2.5` | Assumption. Those families are not launchable. Composer keeps T1 below Sonnet. |
| T2 worker | `claudeAgent` / `claude-sonnet-5-5`. No effort. | `claude-sonnet-5-5`, no `reasoning_effort` | Exact. Drivers pass `--model` and nothing else. |
| T3 worker | `claudeAgent` / `claude-opus-5-5`. No effort. | `claude-opus-5-5`, no `effort` | Exact. |
| X / audit | `codex` / `gpt-6-astra`, `model_reasoning_effort=high`. | `gpt-5.6-sol`, `reasoning: high` | `gpt-6-astra` is not a cloud id. The audit script also accepts `gpt-5.6-sol`. High effort is the real flag. |
| Repo tier A/B/C | Review level, not a model. | No model of its own. | A floors the worker at T3 and requires the audit. B floors at T2; the diff digest is the spec-writer model (assumption: no W3-lite model is pinned). C can route down to T0. |

Escalation is one step, T0 → T1 → T2 → T3, then stop. X is the reviewer, not the next implementer. A T3 that is still red after its one gate retry is left for Zach.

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
