#!/usr/bin/env bash
# Worker launch — ABS / openrouter-transport (LYS-461, T3, Opus via Claude Code).
# Dispatched by the orchestrator. Spec: .agent/SPEC.md
#
# Deps are already installed and ./gates.sh was green at base (314212d) before launch.

set -u
cd "$(dirname "$0")/.."

echo "── worker: ABS / openrouter-transport ──"
echo "branch: $(git branch --show-current)  base: $(git log --oneline -1)"
echo

exec claude --permission-mode auto --model opus \
  "Read .agent/SPEC.md in this worktree and implement it end to end.

That spec is your complete brief: task, definition of done, constraints, canonical examples to imitate, and the assumptions already resolved for you. Follow it exactly and do not ask clarifying questions — where something is still ambiguous, make the conservative call and record it in .agent/SUMMARY.md.

Read AGENTS.md at the repo root before you start writing code.

Two things in the spec need live verification, not memory: check the current OpenRouter docs for whether the provider routing block can be passed per-request on the endpoint you choose, and record the published data-policy wording for Vertex / Azure / Bedrock verbatim.

When the implementation is complete, run ./gates.sh from the repo root. If gates fail, fix from the failure output and retry ONCE; if still red, stop and write what you tried and the remaining failure into .agent/SUMMARY.md. Also run npm test -w @abs/enrichment and report the result.

Then write .agent/SUMMARY.md: what changed (by file), gate results, any assumptions you made beyond the spec, the OpenRouter doc findings, the manual OpenRouter dashboard steps left for Zach, and the drafted share-with-client message for Nick.

Hard stop at the branch: commit your work, but do NOT merge, do NOT push to main, and do NOT deploy or change any Railway or Vercel environment settings."
