# Grok Bot + Cursor cloud agents

Zach texts an ask from his phone. Grok Bot is the orchestrator and the spec
writer. A Cursor cloud agent is the worker, on its own VM. The local fleet
(`bin/launch-worker.sh` and `drivers/`) is unchanged: this path has no
worktree and no multiplexer, so it is not a driver. `grokbot/workflow.yaml`
is the source of truth. `grokbot/cloud-worker-prompt.md` is appended to
every cloud-agent launch.

## Day

Zach texts the ask. Grok Bot creates a Linear issue on the Lysten team with
the `agent-intake` label, in the client project from `workflow.yaml`. It
writes the spec (`skills/spec-writer`), posts the spec and its assumptions
as a comment, moves the issue to In Progress, and launches the cloud agent.
It does not wait for an approval.

If the ask cannot be specced (a required artifact is missing, or the ask
contradicts itself), Grok Bot does not launch. The issue goes to Backlog
with the `pending-artifact` label, and the comment says what is missing.

The agent branches `agent/{client}-{slug}` from `main`, runs `./gates.sh`
(one fix retry), pushes that branch, and opens a **draft** PR. It never
pushes `main`, merges, rebases a shared branch, or deploys. `.agent/` is
gitignored in the target repos, so the summary is the PR body and the
agent's final message. There is no `announce-done.sh`. The run ending is
the signal.

Grok Bot reviews the diff and CI (this replaces the local `codex-audit`
pass) and moves the issue to In Review.

## Evening

Weekdays at 5:30pm ET, Grok Bot sends a digest in suggested merge order.
Each item has the PR link, the preview link, CI status, what changed,
assumptions, pre-merge steps, and — for Tier A — a drafted client update.
It does not send that update, and it does not merge.

## After Zach merges

Zach merges the draft himself. Grok Bot then deletes the remote branch and
moves the Linear issue to Done. `bin/closeout.sh` is the local-worktree
teardown. A cloud run has no worktree, so that script is not used. The
post-merge check is `ci/agent-ci.yml` on `main`, when the repo has it.
