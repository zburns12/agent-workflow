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
#                  [--data-class <class>]
#
#   <worktree>   path to the task worktree (the diff's repo)
#   <base-ref>   what the branch is diffed against, e.g. origin/main or a SHA
#   --context    optional file of task context: what the change does, what the
#                orchestrator already verified, what NOT to re-report. Strongly
#                recommended — without it the audit re-reports things you know.
#   --out        where to write verdict.json / codex.log (default: a temp dir)
#   --data-class the worktree's data class (internal | client-confidential |
#                restricted). Optional when bin/launch-worker.sh launched the
#                worktree: the class is then read from its `launched` record in
#                the decision log. It may raise the recorded class, never lower it.
#
# Exit codes: 0 = audit ran and returned a verdict (read `verdict` for the
# result). 1 = the audit could not run. A failed audit is never a silent pass —
# it exits non-zero and says why, so the caller cannot mistake it for "clean".
# 5 = policy denial (LYS-770): the diff goes to OpenAI, so before codex sees
# anything but the `codex doctor` preflight, the worktree's data class must be
# eligible for provider `openai` (bin/fleet-policy.sh, the launcher's own
# check). The class is --data-class, else the most recent `launched` line in
# ${FLEET_ROUTING_LOG:-$HOME/.local/state/fleet-routing/decisions.log} whose
# worktree is this worktree's real path. No class -> exit 5, one line asking
# for --data-class; denied (restricted work) -> exit 5, one `DENIED:` line, and
# no diff, prompt or file is sent to codex. Then Zach's own review of the diff
# is the independent review. A policy table error exits 1. A log path that
# exists but is not a readable regular file, or a damaged line naming this
# worktree, is also a refusal (exit 5). A log holding a NUL byte anywhere, even
# on a line that does not name this worktree, is refused as a whole (exit 5):
# `read` cannot see past a NUL, so such a log cannot be checked line by line.
# Every audit decision, allowed and refused, is logged (LYS-790): one `audit`
# line in the same decision log, in the launcher's 14-field format (client,
# class, class source, tier X, harness codex, provider openai, model,
# allowed|denied, reason, worktree; never diff text, spec text or a secret).
# An allowed line is written before codex sees the prompt; if it cannot be
# written the audit stops (exit 1) and nothing is sent. An `allowed` line
# records the policy decision, not that the audit completed. A refusal creates
# the log if it is absent (dir 700, file 600, as for the launcher). A refusal
# that cannot be logged still exits 5 and adds one `note:` line saying so,
# except when the log is not a readable regular file: then the append is tried
# quietly and stderr stays the single DENIED: line. The reader skips
# well-formed `audit` lines; they never supply a class.
# Residual: a caller who points FLEET_ROUTING_LOG elsewhere on purpose reaches the
# --data-class-only path; it is never silent (a `note:` line names the log used).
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

WORKTREE="${1:?usage: codex-audit.sh <worktree> <base-ref> [--context <file>] [--out <dir>] [--data-class <class>]}"
BASE_REF="${2:?missing <base-ref>}"
shift 2

CONTEXT_FILE=""
OUT_DIR=""
DATA_CLASS=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --context) CONTEXT_FILE="${2:?--context needs a file}"; shift 2 ;;
        --out)     OUT_DIR="${2:?--out needs a dir}";           shift 2 ;;
        --data-class) DATA_CLASS="${2:?--data-class needs a class}"; shift 2 ;;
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

# Model: override with CODEX_AUDIT_MODEL. gpt-5.5 was hardcoded here until
# 2026-10-15 and the ChatGPT-backed account rejected it ("not supported when
# using Codex with a ChatGPT account"), so every Tier-A verify silently had no
# audit at all — the script exited 1, but nothing re-ran it. gpt-6-astra is the
# account default (~/.codex/config.toml) and found real defects on LYS-576 and
# LYS-577; gpt-6.1-sol and gpt-5.6-sol are also accepted. Verified with a
# one-line `codex exec --model <m>` probe; re-probe before changing the default.
CODEX_AUDIT_MODEL="${CODEX_AUDIT_MODEL:-gpt-6-astra}"

# ── Data-class gate (LYS-770) ────────────────────────────────────────────────
# Nothing below this block runs unless the worktree's class may go to OpenAI.
POLICY="$KIT_ROOT/bin/fleet-policy.sh"
[[ -f "$POLICY" && -r "$POLICY" ]] || {
    echo "error: data-class policy $POLICY is missing or unreadable — nothing was sent to codex" >&2; exit 1; }
# shellcheck source=fleet-policy.sh
source "$POLICY"
WT_REAL="$(cd "$WORKTREE" && pwd -P)"
REC_CLIENT="" REC_CLASS=""
ROUTING_LOG="$(fleet_policy_log_path 2>/dev/null)" || ROUTING_LOG=""
# Every decision is one decision-log line (LYS-790), in the launcher's 14-field
# format: time, kind `audit`, client, slug `-`, class, class source, tier `X`,
# harness `codex`, provider `openai`, key `-`, model, allowed|denied, reason,
# worktree. Only known classes and fixed words go in the class and source
# fields, so the reader below always recognises its own lines.
audit_log() {   # audit_log CLASS DECISION REASON — 0, or 2 if not appended
    local class="$1" source="-"
    fleet_policy_rank "$class" >/dev/null || class="-"
    if [[ -n "$DATA_CLASS" ]]; then source="--data-class"; elif [[ -n "$REC_CLASS" ]]; then source="launch record"; fi
    fleet_policy_log audit "${REC_CLIENT:--}" - "$class" "$source" X codex openai - "$CODEX_AUDIT_MODEL" \
        "$2" "$3" "$WT_REAL"
}
# audit_deny REASON — log a refusal; a refusal that cannot be logged is still
# a refusal, with one line saying so. The caller prints DENIED: and exits 5.
audit_deny() {
    audit_log "${FP_CLASS_LOG:-$DATA_CLASS}" denied "$1" 2>/dev/null \
        || echo "note: this refusal could not be written to the decision log ${ROUTING_LOG:-(no log path)}." >&2
}
# A log path that exists but is not a readable regular file is refused, the
# same rule the launcher's writer applies: a device, FIFO, directory, symlink
# or unreadable file must never read as "no record".
if [[ -n "$ROUTING_LOG" ]] && [[ -e "$ROUTING_LOG" || -L "$ROUTING_LOG" ]] \
    && ! [[ -f "$ROUTING_LOG" && ! -L "$ROUTING_LOG" && -r "$ROUTING_LOG" ]]; then
    echo "DENIED: codex-audit: the decision log $ROUTING_LOG exists but is not a readable regular file. Nothing was sent to codex." >&2
    # the log is the problem: try the append quietly, stderr stays one line
    audit_log "$DATA_CLASS" denied "the decision log is not a readable regular file" 2>/dev/null || true
    exit 5
fi
# A NUL byte hides the rest of its line from `read`, so the raw-line checks
# below could not see it. Counted on the file's bytes, not through `read`; a
# count that cannot be taken refuses the same way.
if [[ -n "$ROUTING_LOG" && -f "$ROUTING_LOG" ]]; then
    # NUL bytes counted in ONE read of the file: an append by a concurrent
    # launcher between two reads can neither fake nor hide a difference.
    rec_nuls="$(set -o pipefail; LC_ALL=C tr -cd '\000' < "$ROUTING_LOG" 2>/dev/null | LC_ALL=C wc -c)" || rec_nuls=""
    rec_nuls="${rec_nuls//[[:space:]]/}"
    if ! [[ "$rec_nuls" =~ ^[0-9]+$ && "$rec_nuls" == 0 ]]; then
        echo "DENIED: codex-audit: the decision log $ROUTING_LOG contains a NUL byte (or could not be checked for one). Nothing was sent to codex." >&2
        # the log is the problem: try the append quietly, stderr stays one line
        audit_log "$DATA_CLASS" denied "the decision log contains a NUL byte" 2>/dev/null || true
        exit 5
    fi
fi
if [[ -n "$ROUTING_LOG" && -f "$ROUTING_LOG" ]]; then
    # The most recent well-formed `launched` line for this worktree wins. The
    # last line is read even without a final newline. A line that mentions this
    # worktree's real path but is not a well-formed `launched` record (14
    # fields, a known class, allowed, an absolute worktree) is a refusal, not a
    # line to skip. A well-formed `audit` line (this script's own, see
    # audit_log) is skipped and never supplies a class. Fields are only
    # compared; the worktree field is resolved in a subshell when it differs
    # textually (a symlinked parent), never executed.
    REC_LINENO=0
    while IFS= read -r rec_line || [[ -n "$rec_line" ]]; do
        REC_LINENO=$((REC_LINENO + 1))
        rec_ok=0
        IFS=$'\t' read -r -a REC_F <<<"$rec_line"
        # `read -a` collapses adjacent tabs and drops edge ones, so the raw
        # line must hold exactly 13 tabs, no empty field and no CR before
        # either record kind can count as well-formed.
        rec_tabs="${rec_line//[!$'\t']/}"
        rec_raw=0
        if [[ ${#rec_tabs} -eq 13 && "$rec_line" != $'\t'* && "$rec_line" != *$'\t' \
            && "$rec_line" != *$'\t\t'* && "$rec_line" != *$'\r'* ]]; then
            rec_raw=1
        fi
        if [[ $rec_raw == 1 && ${#REC_F[@]} -eq 14 && "${REC_F[1]}" == launched && "${REC_F[11]}" == allowed && "${REC_F[13]}" == /* ]] \
            && fleet_policy_rank "${REC_F[4]}" >/dev/null; then
            rec_ok=1
        fi
        if [[ $rec_ok == 0 ]]; then
            if [[ $rec_raw == 1 && ${#REC_F[@]} -eq 14 && "${REC_F[1]}" == audit \
                && "${REC_F[0]}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ \
                && "${REC_F[3]}" == - && "${REC_F[6]}" == X && "${REC_F[7]}" == codex \
                && "${REC_F[8]}" == openai && "${REC_F[9]}" == - && "${REC_F[13]}" == /* ]] \
                && { [[ "${REC_F[5]}" == "launch record" || "${REC_F[5]}" == --data-class || "${REC_F[5]}" == - ]]; } \
                && { { [[ "${REC_F[11]}" == allowed && "${REC_F[12]}" == - ]] && fleet_policy_rank "${REC_F[4]}" >/dev/null; } \
                     || { [[ "${REC_F[11]}" == denied && "${REC_F[12]}" != - ]] \
                          && { [[ "${REC_F[4]}" == - ]] || fleet_policy_rank "${REC_F[4]}" >/dev/null; }; }; }; then
                continue
            fi
            if [[ "$rec_line" == *"$WT_REAL"* ]]; then
                echo "DENIED: codex-audit: line $REC_LINENO of the decision log $ROUTING_LOG names $WT_REAL but is not a well-formed 'launched' record. Nothing was sent to codex." >&2
                REC_CLIENT="" REC_CLASS=""
                audit_deny "line $REC_LINENO of the decision log is not a well-formed record"
                exit 5
            fi
            continue
        fi
        rec_wt="${REC_F[13]}"
        if [[ "$rec_wt" == "$WT_REAL" ]] \
            || { [[ -d "$rec_wt" ]] && [[ "$(cd "$rec_wt" 2>/dev/null && pwd -P)" == "$WT_REAL" ]]; }; then
            REC_CLIENT="${REC_F[2]}" REC_CLASS="${REC_F[4]}"
        fi
    done < "$ROUTING_LOG"
fi
if [[ -z "$DATA_CLASS" && -z "$REC_CLASS" ]]; then
    echo "DENIED: codex-audit: no data class for $WT_REAL — no 'launched' record for it in $ROUTING_LOG; pass --data-class <internal|client-confidential|restricted>. Nothing was sent to codex." >&2
    audit_deny "no data class"
    exit 5
fi
POLICY_RC=0
if [[ -n "$DATA_CLASS" && -n "$REC_CLASS" ]] && fleet_policy_rank "$DATA_CLASS" >/dev/null \
    && [[ "$(fleet_policy_rank "$DATA_CLASS")" -lt "$(fleet_policy_rank "$REC_CLASS" || echo 9)" ]]; then
    FP_CLASS="$DATA_CLASS" FP_REASON="--data-class $DATA_CLASS is lower than the class $REC_CLASS recorded at launch"
    POLICY_RC=5
elif [[ -n "$REC_CLIENT" ]]; then
    # Recorded launch: the client's current floor applies again.
    fleet_policy_decide "$REC_CLIENT" "" "${DATA_CLASS:-$REC_CLASS}" openai - || POLICY_RC=$?
else
    fleet_policy_decide_class "$DATA_CLASS" openai - "--data-class" || POLICY_RC=$?
fi
case "$POLICY_RC" in
    0) [[ -n "$REC_CLASS" ]] \
           || echo "note: no launch record for $WT_REAL in ${ROUTING_LOG:-(no log path)}; class $DATA_CLASS is taken from --data-class and is not verified." >&2
       audit_log "$FP_CLASS" allowed - || {
           echo "error: the audit decision could not be written to the decision log ${ROUTING_LOG:-(no log path)} — nothing was sent to codex" >&2; exit 1; } ;;
    5) echo "DENIED: codex-audit for $WT_REAL: class $FP_CLASS, provider openai: $FP_REASON. Nothing was sent to codex; Zach's own review of the diff is the independent review." >&2
       FP_CLASS_LOG="$FP_CLASS"
       audit_deny "$FP_REASON"
       exit 5 ;;
    *) echo "error: the data-class policy could not decide — nothing was sent to codex" >&2; exit 1 ;;
esac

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
