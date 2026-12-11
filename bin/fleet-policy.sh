#!/usr/bin/env bash
#
# fleet-policy.sh — data classes and the eligibility decision (LYS-770). The
# ONE implementation: bin/launch-worker.sh and bin/codex-audit.sh source it,
# and it runs as a command for anyone else.
#
#   fleet-policy.sh check --client C --provider P --key K [--spec F | --class X]
#
# prints the decision lines
#   data-class: <class> (<client floor | spec header | --class>)
#   eligibility: allowed            or   eligibility: DENIED (<reason>)
# and exits 0 (allowed) or 5 (denied). Usage errors and any unreadable or
# invalid policy table exit 2: an error is never an allow.
#
# Policy (tables in routing/, next to routes.tsv):
#   classes.tsv    client -> class. The client's class is the FLOOR. A spec
#                  header line `- Data class: <class>` (before the first line
#                  starting with `## `), or --class, may name the same class or
#                  a higher one, never a lower one. No row -> denied.
#   providers.tsv  (provider, key) -> max class, plan, source, checked date.
#                  Allowed if and only if the pair has a row and the class is
#                  not higher than its max class.
#   projects.tsv   Linear project id -> client (LYS-791, bin/fleet-intake.sh).
#                  One row per project id; the client must have a row in
#                  classes.tsv. A project with no row is unmapped: never a
#                  default.
#   orchestrators.tsv
#                  name -> harness, provider, model, key (LYS-791). The
#                  orchestrator's highest class is the max class of its
#                  (provider, key) row in providers.tsv, exactly as for a
#                  worker; no row there = it may receive nothing.
# Classes, lowest to highest: internal < client-confidential < restricted.
#
# The tables are DATA, parsed field by field exactly like routes.tsv: never
# sourced, evaluated or expanded; every field plain [A-Za-z0-9._/:@+-]; every
# row validated before any is used. A `checked` date older than
# FLEET_POLICY_MAX_AGE_DAYS (default 180) prints one stderr warning per row and
# does not change the decision.
#
# Decision log (written by the launcher through fleet_policy_log):
#   ${FLEET_ROUTING_LOG:-$HOME/.local/state/fleet-routing/decisions.log}
# one tab-separated line per event, directory 700 / file 600 when created,
# append only, every field stripped of control characters (no tab or newline
# can split a line). No spec text and no secret is ever written to it.
#
# Library API (bash 3.2 safe; never exits, returns 0 / 5 / 2):
#   fleet_policy_load                 validate all four tables (once)
#   fleet_policy_decide CLIENT SPEC CLASS PROVIDER KEY
#                                     SPEC and CLASS may be empty; sets
#                                     FP_CLASS FP_SOURCE FP_DECISION FP_REASON
#   fleet_policy_decide_class CLASS PROVIDER KEY SOURCE
#                                     the pair decision for an already resolved
#                                     class (codex-audit.sh with no client)
#   fleet_policy_print                the two decision lines on stdout
#   fleet_policy_rank CLASS           1 / 2 / 3 on stdout; non-zero if unknown
#   fleet_policy_log FIELD...         append one sanitised line
#   fleet_policy_log_path             the log path on stdout
#   fleet_policy_orchestrator         which orchestrator is asking (below);
#                                     0 resolved, 5 no signal at all, 2 an
#                                     unknown name or a table error. Sets
#                                     FP_ORCH FP_ORCH_HARNESS FP_ORCH_PROVIDER
#                                     FP_ORCH_KEY FP_ORCH_MAX (`-`: none)
#                                     FP_ORCH_SIGNALS
#   fleet_policy_orchestrator_row NAME
#                                     the row for NAME: sets the FP_ORCH_*
#                                     values above; 0, or 5 when no row
#   fleet_policy_project_client PROJECT_ID
#                                     the client on stdout (0), or 5 when the
#                                     project has no row (unmapped)
#   fleet_policy_client_class CLIENT  the client's class on stdout, or 5
#   fleet_policy_decide_orchestrator CLASS SOURCE
#                                     the pair decision (fleet_policy_decide_class)
#                                     for the resolved orchestrator's provider
#                                     and key; FP_REASON names the orchestrator
# Which orchestrator is asking (fleet_policy_orchestrator). Signals, each
# DECLARED by the environment, none proven:
#   FLEET_ORCHESTRATOR=<name>   a row of orchestrators.tsv (bin/pi-orchestrator.sh
#                               exports pi)
#   PI_CODING_AGENT_DIR set     pi (what bin/pi-orchestrator.sh exports)
#   CLAUDECODE=1                claude (Claude Code sets it)
# Every signal present counts: when they disagree, the profile with the LOWER
# highest class wins (a profile whose pair has no providers.tsv row is the
# lowest of all). No signal: no decision (5); callers fail closed or, for the
# launcher, say so. A FLEET_ORCHESTRATOR name with no row: 2.
# Errors are one `error: data-class policy: ...` line on stderr.

FP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../routing" 2>/dev/null && pwd)" || FP_DIR=""
FP_LOADED=0
FP_C_CLIENT=() FP_C_CLASS=()
FP_P_PROVIDER=() FP_P_KEY=() FP_P_MAX=()
FP_J_PROJECT=() FP_J_CLIENT=()
FP_O_NAME=() FP_O_HARNESS=() FP_O_PROVIDER=() FP_O_MODEL=() FP_O_KEY=()
FP_CLASS="-" FP_SOURCE="unresolved" FP_DECISION="denied" FP_REASON="no decision"
# shellcheck disable=SC2034  # FP_ORCH_HARNESS / FP_ORCH_MODEL are read by callers
FP_ORCH="-" FP_ORCH_HARNESS="-" FP_ORCH_PROVIDER="-" FP_ORCH_MODEL="-" FP_ORCH_KEY="-" FP_ORCH_MAX="-" FP_ORCH_SIGNALS=""

fp_err() { echo "error: data-class policy: $* — fail closed, no decision." >&2; }

# fp_clean VALUE — VALUE with every control character (tab, CR, LF, ...)
# replaced by `?`, and empty as `-`. Used for anything printed or logged that
# came from a caller.
fp_clean() {
    local v="$1"
    v="${v//[[:cntrl:]]/?}"
    [[ -n "$v" ]] || v="-"
    printf '%s' "$v"
}

fleet_policy_rank() {
    case "$1" in
        internal)            echo 1 ;;
        client-confidential) echo 2 ;;
        restricted)          echo 3 ;;
        *)                   return 1 ;;
    esac
}

# fp_days Y M D — days since 1970-01-01 (proleptic Gregorian), pure shell.
fp_days() {
    local y=$((10#$1)) m=$((10#$2)) d=$((10#$3)) era yoe mp doy doe
    if [[ $m -le 2 ]]; then y=$((y - 1)); fi
    era=$((y / 400))
    yoe=$((y - era * 400))
    mp=$(((m + 9) % 12))
    doy=$(((153 * mp + 2) / 5 + d - 1))
    doe=$((yoe * 365 + yoe / 4 - yoe / 100 + doy))
    echo $((era * 146097 + doe - 719468))
}

# fp_date_ok YYYY-MM-DD — a real calendar date from year 2000 on.
fp_date_ok() {
    local y m d dim
    [[ "$1" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})$ ]] || return 1
    y=$((10#${BASH_REMATCH[1]})) m=$((10#${BASH_REMATCH[2]})) d=$((10#${BASH_REMATCH[3]}))
    [[ $y -ge 2000 && $m -ge 1 && $m -le 12 && $d -ge 1 ]] || return 1
    case $m in
        2) dim=28
           if [[ $((y % 4)) -eq 0 && ( $((y % 100)) -ne 0 || $((y % 400)) -eq 0 ) ]]; then dim=29; fi ;;
        4 | 6 | 9 | 11) dim=30 ;;
        *) dim=31 ;;
    esac
    [[ $d -le $dim ]]
}

# fp_read_table FILE NFIELDS CHECKFN — every data row, validated by CHECKFN
# with FP_FIELDS / FP_WHERE set. Parsed with `read -a`: whitespace split, no
# expansion of any kind.
fp_read_table() {
    local file="$1" n="$2" check="$3" line lineno=0 f name
    name="routing/${file##*/}"
    [[ -f "$file" && -r "$file" ]] || { fp_err "$name is missing or unreadable"; return 2; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        read -r -a FP_FIELDS <<<"$line"
        FP_WHERE="$name line $lineno"
        [[ "${#FP_FIELDS[@]}" -eq "$n" ]] \
            || { fp_err "$FP_WHERE has ${#FP_FIELDS[@]} fields, not exactly $n"; return 2; }
        for f in "${FP_FIELDS[@]}"; do
            [[ "$f" =~ ^[A-Za-z0-9._/:@+-]+$ ]] \
                || { fp_err "$FP_WHERE has a field with characters outside [A-Za-z0-9._/:@+-]"; return 2; }
        done
        "$check" || return 2
    done < "$file" || { fp_err "$name could not be read"; return 2; }
    return 0
}

fp_check_class_row() {
    local i
    fleet_policy_rank "${FP_FIELDS[1]}" >/dev/null \
        || { fp_err "$FP_WHERE: class '${FP_FIELDS[1]}' is not one of internal|client-confidential|restricted"; return 2; }
    for ((i = 0; i < ${#FP_C_CLIENT[@]}; i++)); do
        [[ "${FP_C_CLIENT[$i]}" != "${FP_FIELDS[0]}" ]] \
            || { fp_err "$FP_WHERE: client '${FP_FIELDS[0]}' appears twice (exactly one row per client)"; return 2; }
    done
    FP_C_CLIENT[${#FP_C_CLIENT[@]}]="${FP_FIELDS[0]}"
    FP_C_CLASS[${#FP_C_CLASS[@]}]="${FP_FIELDS[1]}"
}

fp_check_provider_row() {
    local i p="${FP_FIELDS[0]}" k="${FP_FIELDS[1]}" checked="${FP_FIELDS[5]}" age
    case "$p" in
        anthropic | openai | lmstudio)
            [[ "$k" == "-" ]] || { fp_err "$FP_WHERE: provider '$p' takes no key (key must be '-')"; return 2; } ;;
        openrouter)
            [[ "$k" != "-" ]] || { fp_err "$FP_WHERE: provider openrouter needs a key name (not '-')"; return 2; } ;;
        *)  fp_err "$FP_WHERE: provider '$p' is not one of anthropic|openai|openrouter|lmstudio"; return 2 ;;
    esac
    fleet_policy_rank "${FP_FIELDS[2]}" >/dev/null \
        || { fp_err "$FP_WHERE: max-class '${FP_FIELDS[2]}' is not one of internal|client-confidential|restricted"; return 2; }
    fp_date_ok "$checked" || { fp_err "$FP_WHERE: checked '$checked' is not a date YYYY-MM-DD"; return 2; }
    age=$((FP_TODAY - $(fp_days "${checked:0:4}" "${checked:5:2}" "${checked:8:2}")))
    [[ $age -ge -1 ]] || { fp_err "$FP_WHERE: checked $checked is in the future"; return 2; }
    for ((i = 0; i < ${#FP_P_PROVIDER[@]}; i++)); do
        [[ "${FP_P_PROVIDER[$i]}/${FP_P_KEY[$i]}" != "$p/$k" ]] \
            || { fp_err "$FP_WHERE: provider '$p' key '$k' appears twice (one row per pair)"; return 2; }
    done
    FP_P_PROVIDER[${#FP_P_PROVIDER[@]}]="$p"
    FP_P_KEY[${#FP_P_KEY[@]}]="$k"
    FP_P_MAX[${#FP_P_MAX[@]}]="${FP_FIELDS[2]}"
    if [[ $age -gt $FP_MAX_AGE ]]; then
        FP_STALE="${FP_STALE}warning: data-class policy: $FP_WHERE ($p, key $k) was checked $checked, $age days ago (more than $FP_MAX_AGE): re-read the terms at ${FP_FIELDS[4]} and update the row. The decision is unchanged."$'\n'
    fi
    return 0
}

fp_check_project_row() {
    local i p="${FP_FIELDS[0]}" c="${FP_FIELDS[1]}" known=0
    [[ "$p" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
        || { fp_err "$FP_WHERE: project '$p' is not a Linear project id (a lowercase UUID)"; return 2; }
    for ((i = 0; i < ${#FP_C_CLIENT[@]}; i++)); do
        [[ "${FP_C_CLIENT[$i]}" == "$c" ]] && known=1
    done
    [[ $known == 1 ]] || { fp_err "$FP_WHERE: client '$c' has no row in routing/classes.tsv"; return 2; }
    for ((i = 0; i < ${#FP_J_PROJECT[@]}; i++)); do
        [[ "${FP_J_PROJECT[$i]}" != "$p" ]] \
            || { fp_err "$FP_WHERE: project '$p' appears twice (exactly one row per project)"; return 2; }
    done
    FP_J_PROJECT[${#FP_J_PROJECT[@]}]="$p"
    FP_J_CLIENT[${#FP_J_CLIENT[@]}]="$c"
}

fp_check_orchestrator_row() {
    local i n="${FP_FIELDS[0]}" h="${FP_FIELDS[1]}" p="${FP_FIELDS[2]}" k="${FP_FIELDS[4]}"
    [[ "$n" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || { fp_err "$FP_WHERE: name '$n' must match [a-z][a-z0-9-]{0,31}"; return 2; }
    case "$h/$p" in
        claude/anthropic | codex/openai | pi/openrouter | pi/lmstudio) ;;
        *) fp_err "$FP_WHERE: harness '$h' cannot use provider '$p' (claude: anthropic; codex: openai; pi: openrouter|lmstudio)"; return 2 ;;
    esac
    if [[ "$p" == openrouter ]]; then
        [[ "$k" != "-" ]] || { fp_err "$FP_WHERE: provider openrouter needs a key name (not '-')"; return 2; }
    else
        [[ "$k" == "-" ]] || { fp_err "$FP_WHERE: provider '$p' takes no key (key must be '-')"; return 2; }
    fi
    for ((i = 0; i < ${#FP_O_NAME[@]}; i++)); do
        [[ "${FP_O_NAME[$i]}" != "$n" ]] \
            || { fp_err "$FP_WHERE: orchestrator '$n' appears twice (exactly one row per name)"; return 2; }
    done
    FP_O_NAME[${#FP_O_NAME[@]}]="$n"
    FP_O_HARNESS[${#FP_O_HARNESS[@]}]="$h"
    FP_O_PROVIDER[${#FP_O_PROVIDER[@]}]="$p"
    FP_O_MODEL[${#FP_O_MODEL[@]}]="${FP_FIELDS[3]}"
    FP_O_KEY[${#FP_O_KEY[@]}]="$k"
}

# fleet_policy_load — read and validate all four tables, once. 0 or 2.
fleet_policy_load() {
    local today
    [[ "$FP_LOADED" == 1 ]] && return 0
    FP_C_CLIENT=() FP_C_CLASS=() FP_P_PROVIDER=() FP_P_KEY=() FP_P_MAX=() FP_STALE=""
    FP_J_PROJECT=() FP_J_CLIENT=() FP_O_NAME=() FP_O_HARNESS=() FP_O_PROVIDER=() FP_O_MODEL=() FP_O_KEY=()
    [[ -n "$FP_DIR" && -d "$FP_DIR" ]] || { fp_err "the routing/ directory next to bin/fleet-policy.sh is missing"; return 2; }
    FP_MAX_AGE="${FLEET_POLICY_MAX_AGE_DAYS:-180}"
    [[ "$FP_MAX_AGE" =~ ^[0-9]{1,6}$ ]] \
        || { fp_err "FLEET_POLICY_MAX_AGE_DAYS must be a whole number of days, got '$(fp_clean "$FP_MAX_AGE")'"; return 2; }
    FP_MAX_AGE=$((10#$FP_MAX_AGE))
    today="$(date +%Y-%m-%d)" && fp_date_ok "$today" || { fp_err "could not read today's date"; return 2; }
    FP_TODAY="$(fp_days "${today:0:4}" "${today:5:2}" "${today:8:2}")"
    fp_read_table "$FP_DIR/classes.tsv" 2 fp_check_class_row || return 2
    [[ ${#FP_C_CLIENT[@]} -gt 0 ]] || { fp_err "routing/classes.tsv has no rows"; return 2; }
    fp_read_table "$FP_DIR/providers.tsv" 6 fp_check_provider_row || return 2
    [[ ${#FP_P_PROVIDER[@]} -gt 0 ]] || { fp_err "routing/providers.tsv has no rows"; return 2; }
    fp_read_table "$FP_DIR/projects.tsv" 2 fp_check_project_row || return 2
    [[ ${#FP_J_PROJECT[@]} -gt 0 ]] || { fp_err "routing/projects.tsv has no rows"; return 2; }
    fp_read_table "$FP_DIR/orchestrators.tsv" 5 fp_check_orchestrator_row || return 2
    [[ ${#FP_O_NAME[@]} -gt 0 ]] || { fp_err "routing/orchestrators.tsv has no rows"; return 2; }
    [[ -z "$FP_STALE" ]] || printf '%s' "$FP_STALE" >&2
    FP_LOADED=1
    return 0
}

# fp_spec_header SPEC — count the class lines before the first `## ` line
# (FP_HDR_COUNT) and keep the last one's value (FP_HDR_VALUE). The scan runs
# under LC_ALL=C (local to this function), so the same bytes give the same
# answer in every caller's locale. A class line is a header line that, after
# its leading non-alphanumeric bytes (list marker, `*`, spaces, stray bytes),
# BEGINS with `data`, then at most 8 bytes of anything, then `class` (any
# case): a near-miss spelling (`Data-classification`, a non-breaking space, no
# colon) counts as a class line and is then refused as unknown, never ignored.
# A `data…class` later in a line (a title, Linear URL, branch or worktree path
# carrying the task slug) does not count. The
# value is what follows the line's first `:`, and only when the label before
# it is exactly `data class` (one space, `-` or `_` between, any case,
# markdown decoration around); no `:` or any other label makes it unknown. 0 or 2.
fp_spec_header() {
    local LC_ALL=C line
    FP_HDR_COUNT=0 FP_HDR_VALUE=""
    [[ -f "$1" && -r "$1" ]] || { fp_err "spec $(fp_clean "$1") is missing or unreadable"; return 2; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ "$line" == "## "* ]] && break
        if [[ "$line" =~ ^[^A-Za-z0-9]*[Dd][Aa][Tt][Aa].{0,8}[Cc][Ll][Aa][Ss][Ss] ]]; then
            FP_HDR_COUNT=$((FP_HDR_COUNT + 1))
            if [[ "$line" != *:* ]]; then
                FP_HDR_VALUE="?no-colon"
            elif [[ "${line%%:*}" =~ ^[^A-Za-z0-9]*[Dd][Aa][Tt][Aa][\ _-][Cc][Ll][Aa][Ss][Ss][^A-Za-z0-9]*$ ]]; then
                FP_HDR_VALUE="${line#*:}"
            else
                FP_HDR_VALUE="?other-label"
            fi
        fi
    done < "$1" || { fp_err "spec $(fp_clean "$1") could not be read"; return 2; }
    # Trim whitespace and markdown decoration around the value; anything else
    # left in it (two words, a note, a non-ASCII byte) makes it an unknown class.
    if [[ "$FP_HDR_VALUE" =~ ^[[:space:]*\`_]*([^[:space:]*\`_]*)[[:space:]*\`_]*$ ]]; then
        FP_HDR_VALUE="${BASH_REMATCH[1]}"
    else
        FP_HDR_VALUE="?unparsed"
    fi
    return 0
}

fp_deny() { FP_DECISION="denied"; FP_REASON="$(fp_clean "$1")"; return 5; }

# fleet_policy_decide_class CLASS PROVIDER KEY SOURCE — the pair decision.
fleet_policy_decide_class() {
    local class="$1" provider="$2" key="$3" want max="" i
    FP_DECISION="denied" FP_REASON=""
    fleet_policy_load || return 2
    FP_CLASS="$(fp_clean "$class")" FP_SOURCE="$(fp_clean "$4")"
    want="$(fleet_policy_rank "$class")" || { FP_CLASS="-"; fp_deny "unknown data class"; return 5; }
    for ((i = 0; i < ${#FP_P_PROVIDER[@]}; i++)); do
        if [[ "${FP_P_PROVIDER[$i]}" == "$provider" && "${FP_P_KEY[$i]}" == "$key" ]]; then max="${FP_P_MAX[$i]}"; fi
    done
    [[ -n "$max" ]] || { fp_deny "no row for provider $provider key $key in routing/providers.tsv"; return 5; }
    [[ "$want" -le "$(fleet_policy_rank "$max")" ]] \
        || { fp_deny "class $class is higher than the max class $max of provider $provider key $key"; return 5; }
    FP_DECISION="allowed" FP_REASON=""
    return 0
}

# fleet_policy_decide CLIENT SPEC CLASS PROVIDER KEY — resolve the class
# (client floor, raised by the spec header or CLASS), then the pair decision.
fleet_policy_decide() {
    local client="$1" spec="$2" flag="$3" provider="$4" key="$5" floor="" i via value
    FP_CLASS="-" FP_SOURCE="unresolved" FP_DECISION="denied" FP_REASON=""
    fleet_policy_load || return 2
    FP_HDR_COUNT=0 FP_HDR_VALUE=""
    if [[ -n "$spec" ]]; then fp_spec_header "$spec" || return 2; fi
    for ((i = 0; i < ${#FP_C_CLIENT[@]}; i++)); do
        if [[ "${FP_C_CLIENT[$i]}" == "$client" ]]; then floor="${FP_C_CLASS[$i]}"; fi
    done
    [[ -n "$floor" ]] || { fp_deny "client '$client' has no row in routing/classes.tsv"; return 5; }
    if [[ -n "$flag" ]]; then
        via="--class" value="$flag"
    elif [[ $FP_HDR_COUNT -gt 1 ]]; then
        fp_deny "the spec header has $FP_HDR_COUNT 'Data class:' lines (at most one)"; return 5
    elif [[ $FP_HDR_COUNT -eq 1 ]]; then
        via="spec header" value="$FP_HDR_VALUE"
    else
        fleet_policy_decide_class "$floor" "$provider" "$key" "client floor"
        return $?
    fi
    fleet_policy_rank "$value" >/dev/null || { fp_deny "the $via names an unknown data class"; return 5; }
    [[ "$(fleet_policy_rank "$value")" -ge "$(fleet_policy_rank "$floor")" ]] \
        || { fp_deny "the $via names class $value, lower than client '$client' floor $floor"; return 5; }
    fleet_policy_decide_class "$value" "$provider" "$key" "$via"
}

# fleet_policy_client_class CLIENT — the client's class on stdout; 5 when the
# client has no row, 2 on a table error.
fleet_policy_client_class() {
    local i
    fleet_policy_load || return 2
    for ((i = 0; i < ${#FP_C_CLIENT[@]}; i++)); do
        if [[ "${FP_C_CLIENT[$i]}" == "$1" ]]; then printf '%s\n' "${FP_C_CLASS[$i]}"; return 0; fi
    done
    return 5
}

# fleet_policy_project_client PROJECT_ID — the client on stdout; 5 when the
# project has no row (unmapped: never a default), 2 on a table error.
fleet_policy_project_client() {
    local i
    fleet_policy_load || return 2
    for ((i = 0; i < ${#FP_J_PROJECT[@]}; i++)); do
        if [[ "${FP_J_PROJECT[$i]}" == "$1" ]]; then printf '%s\n' "${FP_J_CLIENT[$i]}"; return 0; fi
    done
    return 5
}

# fp_pair_max PROVIDER KEY — the pair's max class on stdout, `-` when it has
# no row in providers.tsv (it may receive nothing).
fp_pair_max() {
    local i max="-"
    for ((i = 0; i < ${#FP_P_PROVIDER[@]}; i++)); do
        if [[ "${FP_P_PROVIDER[$i]}" == "$1" && "${FP_P_KEY[$i]}" == "$2" ]]; then max="${FP_P_MAX[$i]}"; fi
    done
    printf '%s\n' "$max"
}

# fleet_policy_orchestrator_row NAME — the FP_ORCH_* values of NAME's row;
# 0, 5 (no row) or 2 (a table error).
fleet_policy_orchestrator_row() {
    local i
    fleet_policy_load || return 2
    for ((i = 0; i < ${#FP_O_NAME[@]}; i++)); do
        if [[ "${FP_O_NAME[$i]}" == "$1" ]]; then
            FP_ORCH="${FP_O_NAME[$i]}" FP_ORCH_HARNESS="${FP_O_HARNESS[$i]}" FP_ORCH_PROVIDER="${FP_O_PROVIDER[$i]}"
            FP_ORCH_MODEL="${FP_O_MODEL[$i]}" FP_ORCH_KEY="${FP_O_KEY[$i]}"
            FP_ORCH_MAX="$(fp_pair_max "$FP_ORCH_PROVIDER" "$FP_ORCH_KEY")"
            return 0
        fi
    done
    return 5
}

# fleet_policy_orchestrator — which orchestrator is asking (see the header):
# every signal present is a candidate, the one with the lowest highest class
# wins (ties: the first in the order FLEET_ORCHESTRATOR, PI_CODING_AGENT_DIR,
# CLAUDECODE). 0 resolved, 5 no signal, 2 an unknown name or a table error.
fleet_policy_orchestrator() {
    local cands=() c best="" best_rank=99 r
    # shellcheck disable=SC2034  # FP_ORCH_HARNESS / FP_ORCH_MODEL are read by callers
    FP_ORCH="-" FP_ORCH_HARNESS="-" FP_ORCH_PROVIDER="-" FP_ORCH_MODEL="-" FP_ORCH_KEY="-" FP_ORCH_MAX="-" FP_ORCH_SIGNALS=""
    fleet_policy_load || return 2
    if [[ -n "${FLEET_ORCHESTRATOR:-}" ]]; then
        cands[${#cands[@]}]="$FLEET_ORCHESTRATOR"; FP_ORCH_SIGNALS="FLEET_ORCHESTRATOR=$(fp_clean "$FLEET_ORCHESTRATOR")"
    fi
    if [[ -n "${PI_CODING_AGENT_DIR:-}" ]]; then
        cands[${#cands[@]}]=pi; FP_ORCH_SIGNALS="${FP_ORCH_SIGNALS:+$FP_ORCH_SIGNALS }PI_CODING_AGENT_DIR"
    fi
    if [[ "${CLAUDECODE:-}" == 1 ]]; then
        cands[${#cands[@]}]=claude; FP_ORCH_SIGNALS="${FP_ORCH_SIGNALS:+$FP_ORCH_SIGNALS }CLAUDECODE=1"
    fi
    [[ ${#cands[@]} -gt 0 ]] || return 5
    for c in "${cands[@]}"; do
        fleet_policy_orchestrator_row "$c" \
            || { fp_err "orchestrator '$(fp_clean "$c")' (from $FP_ORCH_SIGNALS) has no row in routing/orchestrators.tsv"; FP_ORCH="-"; return 2; }
        r=0
        [[ "$FP_ORCH_MAX" == "-" ]] || r="$(fleet_policy_rank "$FP_ORCH_MAX")"
        if [[ $r -lt $best_rank ]]; then best="$c" best_rank=$r; fi
    done
    fleet_policy_orchestrator_row "$best" || return 2
    return 0
}

# fleet_policy_decide_orchestrator CLASS SOURCE — may the resolved
# orchestrator (fleet_policy_orchestrator) receive CLASS? The pair decision
# of fleet_policy_decide_class for its provider and key. 0 / 5 / 2.
fleet_policy_decide_orchestrator() {
    local rc=0
    [[ "$FP_ORCH" != "-" ]] || { FP_DECISION="denied" FP_REASON="no orchestrator resolved"; return 5; }
    fleet_policy_decide_class "$1" "$FP_ORCH_PROVIDER" "$FP_ORCH_KEY" "$2" || rc=$?
    [[ $rc -ne 5 ]] || FP_REASON="orchestrator $FP_ORCH: $FP_REASON"
    return $rc
}

fleet_policy_print() {
    echo "data-class: $FP_CLASS ($FP_SOURCE)"
    if [[ "$FP_DECISION" == allowed ]]; then
        echo "eligibility: allowed"
    else
        echo "eligibility: DENIED ($FP_REASON)"
    fi
}

fleet_policy_log_path() {
    printf '%s\n' "${FLEET_ROUTING_LOG:-${HOME:?HOME is not set}/.local/state/fleet-routing/decisions.log}"
}

# fleet_policy_log FIELD... — append one tab-separated line: UTC time, then
# every FIELD with control characters replaced (so no value can add a field or
# a line). Creates the directory (700) and file (600). If the file is not empty
# and its last byte is not a newline, the same append writes a newline first,
# so a new line is never glued onto an unterminated one; if that byte cannot be
# read, nothing is appended. 0, or 2 with one error.
fleet_policy_log() {
    local log dir f out sep="" last
    log="$(fleet_policy_log_path 2>/dev/null)" || { fp_err "no decision log path (HOME and FLEET_ROUTING_LOG are unset)"; return 2; }
    dir="$(dirname "$log")"
    if [[ ! -d "$dir" ]]; then
        (umask 077 && mkdir -p "$dir") 2>/dev/null || { fp_err "cannot create the decision log directory $(fp_clean "$dir")"; return 2; }
    fi
    if [[ -L "$log" || ( -e "$log" && ! -f "$log" ) ]]; then
        fp_err "the decision log $(fp_clean "$log") is not a regular file"; return 2
    fi
    out="$(date -u +%Y-%m-%dT%H:%M:%SZ)" || { fp_err "could not read the clock"; return 2; }
    for f in "$@"; do out="$out"$'\t'"$(fp_clean "$f")"; done
    if [[ -s "$log" ]]; then
        last="$(set -o pipefail; tail -c 1 -- "$log" 2>/dev/null | od -An -tu1 2>/dev/null)" \
            || { fp_err "cannot read the last byte of the decision log $(fp_clean "$log")"; return 2; }
        last="${last//[[:space:]]/}"
        [[ -n "$last" ]] || { fp_err "cannot read the last byte of the decision log $(fp_clean "$log")"; return 2; }
        [[ "$last" == 10 ]] || sep=$'\n'
    fi
    (umask 077 && printf '%s%s\n' "$sep" "$out" >> "$log") 2>/dev/null \
        || { fp_err "cannot append to the decision log $(fp_clean "$log")"; return 2; }
    return 0
}

fp_main() {
    local client="" provider="" key="" spec="" class="" have_key=0 rc=0
    local usage="usage: fleet-policy.sh check --client C --provider P --key K [--spec F | --class X]"
    [[ "${1:-}" == check ]] || { echo "$usage" >&2; return 2; }
    shift
    while [[ $# -gt 0 ]]; do
        [[ $# -ge 2 ]] || { echo "$usage" >&2; return 2; }
        case "$1" in
            --client)   client="$2" ;;
            --provider) provider="$2" ;;
            --key)      key="$2"; have_key=1 ;;
            --spec)     spec="$2" ;;
            --class)    class="$2" ;;
            *)          echo "$usage" >&2; return 2 ;;
        esac
        shift 2
    done
    [[ -n "$client" && -n "$provider" && $have_key == 1 && -n "$key" ]] || { echo "$usage" >&2; return 2; }
    [[ -z "$spec" || -z "$class" ]] || { echo "error: --spec and --class are exclusive. $usage" >&2; return 2; }
    fleet_policy_decide "$client" "$spec" "$class" "$provider" "$key" || rc=$?
    [[ $rc -eq 0 || $rc -eq 5 ]] || return 2
    fleet_policy_print
    return $rc
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -uo pipefail
    fp_main "$@"
    exit $?
fi
