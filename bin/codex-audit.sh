#!/usr/bin/env bash
#
# codex-audit.sh — the cross-vendor verification pass.
#
# Runs an OpenAI model via `codex exec` read-only over a branch's diff and returns a
# schema-enforced JSON verdict. This is the Tier-A review step in the dispatch
# skill's verify procedure: the implementer and every prior review pass are
# Anthropic-family, so their blind spots correlate. A different vendor reading
# the same diff is the only part of the pipeline that can break that.
#
# Usage:
#   codex-audit.sh <worktree> <base-ref> [--context <file>] [--out <dir>]
#
#   <worktree>   path to the task worktree (the diff's repo)
#   <base-ref>   what the branch is diffed against, e.g. origin/main or a SHA
#   --context    optional file of task context: what the change does, what the
#                orchestrator already verified, what NOT to re-report. Strongly
#                recommended — without it the audit re-reports things you know.
#   --out        where to write verdict.json / codex.log (default: a temp dir)
#
# Exit codes: 0 = audit ran and returned a verdict (read `verdict` for the
# result). 1 = the audit could not run. A failed audit is never a silent pass —
# it exits non-zero and says why, so the caller cannot mistake it for "clean".
#
# WHY THIS IS A SCRIPT AND NOT AN AGENT
# It used to be a persona subagent whose documented startup ran a helper under
# ~/.claude/LIFEOS/. That tree was removed in 2026-07 and the helper went with
# it. The agent did not fail loudly — each invocation independently decided
# whether to improvise around the missing helper (real codex pass) or to review
# the diff itself and report that (no cross-vendor value). Of five real codex
# invocations in the 90 days to 2026-08-06, zero used the helper, and at least
# one Forge run fell back to self-review. A degraded pass reads almost exactly
# like a real one, so the failure was invisible unless the agent disclosed it.
# A script either runs codex or exits non-zero. That is the whole point.

set -uo pipefail

WORKTREE="${1:?usage: codex-audit.sh <worktree> <base-ref> [--context <file>] [--out <dir>]}"
BASE_REF="${2:?missing <base-ref>}"
shift 2

CONTEXT_FILE=""
OUT_DIR=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --context) CONTEXT_FILE="${2:?--context needs a file}"; shift 2 ;;
        --out)     OUT_DIR="${2:?--out needs a dir}";           shift 2 ;;
        *) echo "error: unknown argument: $1" >&2; exit 1 ;;
    esac
done

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCHEMA="$KIT_ROOT/codex-audit.schema.json"

[[ -d "$WORKTREE" ]]  || { echo "error: no such worktree: $WORKTREE" >&2; exit 1; }
[[ -f "$SCHEMA" ]]    || { echo "error: schema missing: $SCHEMA" >&2; exit 1; }
[[ -z "$CONTEXT_FILE" || -f "$CONTEXT_FILE" ]] \
    || { echo "error: no such context file: $CONTEXT_FILE" >&2; exit 1; }

WORKTREE="$(cd "$WORKTREE" && pwd)"
OUT_DIR="${OUT_DIR:-$(mktemp -d -t codex-audit)}"
mkdir -p "$OUT_DIR"

# ── Preflight ────────────────────────────────────────────────────────────────
# Fail loudly here rather than letting a broken install look like a clean audit.
command -v codex >/dev/null 2>&1 || {
    echo "error: codex CLI not found — cannot run the cross-vendor pass" >&2; exit 1; }

if ! codex doctor >"$OUT_DIR/doctor.log" 2>&1; then
    echo "error: 'codex doctor' reports unhealthy — see $OUT_DIR/doctor.log" >&2
    tail -n 15 "$OUT_DIR/doctor.log" >&2
    exit 1
fi

git -C "$WORKTREE" rev-parse --verify --quiet "$BASE_REF" >/dev/null || {
    echo "error: base ref not found in $WORKTREE: $BASE_REF" >&2; exit 1; }

DIFF_FILES=$(git -C "$WORKTREE" diff --name-only "$BASE_REF"...HEAD | wc -l | tr -d ' ')
[[ "$DIFF_FILES" -gt 0 ]] || {
    echo "error: empty diff against $BASE_REF — nothing to audit" >&2; exit 1; }

# ── Prompt ───────────────────────────────────────────────────────────────────
PROMPT_FILE="$OUT_DIR/prompt.txt"
{
    cat <<EOF
CROSS-VENDOR CODE AUDIT — read-only. Do not modify, create, or delete any file.

You are an OpenAI model auditing a change written by Claude (Anthropic) and already
reviewed by other Anthropic-family models. Your value here is precisely that you
are a different model: the implementer and the prior reviewers share a training
distribution and therefore share blind spots. Hunt for what they would have
rationalized as fine.

Repository: $WORKTREE
Base ref:   $BASE_REF
Branch:     $(git -C "$WORKTREE" rev-parse --abbrev-ref HEAD)
Files changed: $DIFF_FILES

Read the diff with:
  git diff $BASE_REF...HEAD
and read whatever surrounding files you need for context. The diff alone is not
enough to judge most defects — open the callers and the callees.

WHAT COUNTS AS A FINDING
Only something you can substantiate with a concrete failure scenario: specific
input or state -> specific wrong outcome. "Could be unsafe", "consider adding",
naming, formatting, and missing comments are NOT findings. Prioritise, in order:
  1. Security: authorization bypass, privilege escalation, injection, secret
     exposure, unsafe defaults.
  2. Correctness: wrong results, lost or corrupted data, unhandled error paths,
     race conditions, off-by-one, incorrect regex or boundary logic.
  3. Contract violations: an API, schema, migration, or config that does not do
     what its callers assume.

An empty findings array is a valid and valuable result. Do not pad. A confident
"I checked these five things and they are sound" is worth more than a speculative
finding, and padding destroys the signal this pass exists to provide.
EOF
    if [[ -n "$CONTEXT_FILE" ]]; then
        echo
        echo "── TASK CONTEXT AND WHAT HAS ALREADY BEEN VERIFIED ──"
        echo "(Do not re-report anything listed as already verified unless you can"
        echo " show it is actually wrong. Say so explicitly if you can.)"
        echo
        cat "$CONTEXT_FILE"
    fi
    echo
    echo "Return ONLY the JSON object required by the output schema."
} > "$PROMPT_FILE"

# ── Run ──────────────────────────────────────────────────────────────────────
VERDICT="$OUT_DIR/verdict.json"
echo "codex-audit: auditing $DIFF_FILES changed file(s) against $BASE_REF with ${CODEX_AUDIT_MODEL:-gpt-6-astra} …" >&2

# Model: override with CODEX_AUDIT_MODEL. gpt-5.5 was hardcoded here until
# 2026-10-15 and the ChatGPT-backed account rejected it ("not supported when
# using Codex with a ChatGPT account"), so every Tier-A verify silently had no
# audit at all — the script exited 1, but nothing re-ran it. gpt-6-astra is the
# account default (~/.codex/config.toml) and found real defects on LYS-576 and
# LYS-577; gpt-6.1-sol and gpt-5.6-sol are also accepted. Verified with a
# one-line `codex exec --model <m>` probe; re-probe before changing the default.
CODEX_AUDIT_MODEL="${CODEX_AUDIT_MODEL:-gpt-6-astra}"

codex exec \
    --model "$CODEX_AUDIT_MODEL" \
    -c model_reasoning_effort=high \
    --sandbox read-only \
    --ephemeral \
    --skip-git-repo-check \
    --cd "$WORKTREE" \
    --output-schema "$SCHEMA" \
    --output-last-message "$VERDICT" \
    - < "$PROMPT_FILE" > "$OUT_DIR/codex.log" 2>&1
CODEX_RC=$?

if [[ $CODEX_RC -ne 0 ]]; then
    echo "error: codex exec failed (exit $CODEX_RC) — see $OUT_DIR/codex.log" >&2
    tail -n 20 "$OUT_DIR/codex.log" >&2
    exit 1
fi

# The schema is enforced by codex, but an empty or unparseable file still means
# we have no verdict — and "no verdict" must never read as "no findings".
if [[ ! -s "$VERDICT" ]] || ! python3 -m json.tool "$VERDICT" >/dev/null 2>&1; then
    echo "error: codex returned no parseable verdict — see $OUT_DIR/codex.log" >&2
    exit 1
fi

echo "codex-audit: verdict at $VERDICT" >&2
cat "$VERDICT"
