#!/usr/bin/env bash
#
# drivers/herdr.sh — fleet driver for the herdr control plane (LYS-699).
# Contract: drivers/_contract.sh. Pin: drivers/herdr.env (herdr 0.9.5,
# protocol 22). Implements all five operations against the herdr CLI and,
# for prompt, its socket API:
#
#   spawn   worktree via bin/dispatch.sh (origin's default branch, no
#           upstream, refuses an existing branch — the cmux rule), spec copied
#           to <worktree>/.agent/SPEC.md, then in the dedicated named herdr
#           session ${FLEET_HERDR_SESSION:-fleet} (headless server started if
#           it is not running; never `default`): a workspace labelled
#           {client}/{slug} with cwd = the worktree, its pane renamed the same,
#           and `herdr agent start` of the tier's agent CLI (claudeAgent ->
#           claude, codex -> codex) with --model pinned and permission mode
#           ${FLEET_HERDR_PERMISSION_MODE:-auto}. The opening prompt is a short
#           preamble naming the branch, the worktree and `.agent/SPEC.md is
#           your spec`: herdr types the agent command line into the pane's
#           shell, and macOS caps one canonical input line at ~1 KiB, so the
#           spec itself cannot ride on that line.
#   state   `pane get` + `agent get` -> herdr_map_state (table below).
#   output  `pane read --source recent-unwrapped --lines 1000` (herdr's cap):
#           the pane's recent screen + scrollback as text.
#   prompt  `agent.prompt` over the session's socket (newline-delimited JSON,
#           text read from a file by python — never argv). herdr caps one
#           socket request at 1 MiB; a larger turn is refused before sending.
#   kill    closes the agent's pane by id, which ends the agent process;
#           herdr then drops the workspace if that was its last pane. Never
#           closes a workspace (another client may have split a pane into it).
#           Idempotent. Never touches the worktree, the session server, or
#           any other pane.
#
# Handle: herdr:<session>/<paneId>/<terminalId>. paneId (e.g. w3:p1) is
# herdr's stable public id — never reused within a server — and terminalId
# (term_…) identifies the terminal the agent was started in, so a pane id
# that ever came to host another terminal reads as `dead`, never as someone
# else's worker. Display names (workspace label, agent name) are not used.
#
# Environment:
#   FLEET_HERDR_SESSION          herdr session (default fleet; `default` refused)
#   FLEET_HERDR_PERMISSION_MODE  claude --permission-mode (default auto)
#   HERDR_SOCKET_PATH / HERDR_SESSION / HERDR_*_ID are unset on entry: every
#   call names the session explicitly (`--session` wins over both upstream).
#
# Server environment: a server this driver starts gets an ALLOWLISTED
# environment (HOME USER LOGNAME SHELL LANG LC_ALL TMPDIR SSH_AUTH_SOCK
# XDG_CONFIG_HOME XDG_STATE_HOME HERDR_CONFIG_PATH, and PATH without cmux
# shim entries). Panes inherit the server's environment, and an orchestrator
# running inside Claude Code / cmux carries CLAUDECODE, CLAUDE_CODE_*, CMUX_*,
# T3CODE_THREADS_TOKEN and wrapper-shim PATH entries that would otherwise
# reach every worker. So spawn only REUSES a server this driver started:
# on start it records an ownership marker,
#   ${FLEET_HERDR_STATE_DIR:-${XDG_STATE_HOME:-~/.local/state}/fleet-herdr}/<session>.server
# holding the server's pid (`$!` of the exec chain IS the server process),
# its `ps -o lstart=` start time, and the inode of the session socket. On
# reuse all three must still match and the pid's command line must be
# `… --session <session> server`; anything else (a server started by
# `herdr session attach`, any restart, a live handoff) is FOREIGN and spawn
# refuses before cutting the worktree. FLEET_HERDR_ALLOW_FOREIGN_SERVER=1
# proceeds anyway with a loud warning. Attaching a client to a
# driver-started server is fine: the server keeps its environment.
# The marker lives outside ~/.config/herdr deliberately: the kit does not
# write into herdr's own config tree.
#
# ── State mapping (herdr 0.9.5; source at tag v0.9.5) ───────────────────────
# herdr's agent status vocabulary is AgentStatus = idle | working | blocked |
# done | unknown (src/api/schema/common.rs). `pane report-agent` accepts only
# idle | working | blocked | unknown (PaneAgentState); `done` is never reported
# by anyone — the server derives it as idle + not yet seen by a client
# (src/app/api_helpers.rs pane_agent_status), and `idle` is the same state
# after a client focused the pane.
#
# Where the status comes from. herdr holds "full-lifecycle hook authority"
# only for (source, agent) = herdr:{pi,omp,mastracode,opencode,kilo,kimi}
# with that integration installed (src/detect/mod.rs
# full_lifecycle_hook_authority); then screen detection is skipped and
# `agent get` reports screen_detection_skipped: true. For EVERY other case —
# including claude and codex — the status is a heuristic: PTY activity plus
# screen rules from a detection manifest (src/detect/manifest.rs). The claude
# and codex integrations at 0.9.5 (HERDR_INTEGRATION_VERSION=11) report the
# session identity only (SessionStart -> `pane report-agent-session`); their
# old working/idle/blocked hooks are explicitly REMOVED on install
# (src/integration/claude_settings.rs HOOK_REMOVALS). Observed live on
# 2026-11-12: claude in herdr always has screen_detection_skipped false, and
# `agent explain` names the matched screen rule (live_prompt_box -> idle,
# bash_permission_prompt -> blocked) from manifest
# remote:~/.local/state/herdr/agent-detection/remote/claude.toml 2026.10.11.1
# — a REMOTE manifest herdr refreshes on its own ([update] manifest_check),
# so the rules can change without the binary changing.
#
# Checked in this order; the first matching row wins.
#   session server not running (server_not_running) ......... dead
#   pane gone (pane_not_found) ............................... dead
#   pane now hosts a different terminal than the handle's .... dead
#     (incl. a pane herdr restored after a server restart, even with the
#     agent resumed in it: that resume drops the --model pin; see locate)
#   no agent in the pane any more (agent_not_found: the agent
#     exited, was released, or another program took over) .... dead
#   status   explicit report?               herdr derives it from
#   blocked  either ....................... blocked
#            hook report `blocked`, or the screen rules recognised an
#            approval/question UI (visible_blocker). herdr positively reports
#            the agent waiting on a human either way, and `agent prompt`
#            itself refuses a blocked agent.
#   done     explicit (hook authority) .... done
#            idle reported by the agent's own lifecycle hook after work,
#            not yet seen by a client.
#   done     heuristic .................... working
#            screen/PTY went quiet after activity — a stall and a finish
#            look the same. Every claude/codex `done` at 0.9.5.
#   idle     explicit, completion_seq set . done
#            the same explicit completion after a client looked at it
#            (focus marks it seen; completion_seq survives that).
#   idle     explicit, no completion_seq .. working
#            the agent reported idle without having completed work (fresh
#            start, or an idle that followed no working/blocked state).
#   idle     heuristic .................... working
#   working  either ....................... working
#   unknown  either (agent present, herdr cannot classify) .. working
#   empty / any other value .............................................. working
# So with herdr 0.9.5 a claude/codex worker never reads `done` here; it reads
# `working` until it exits (`dead`) or blocks. That is a finding for LYS-700,
# not something this driver papers over. `done` is only ever a claim: verify
# SUMMARY.md, git log and gates first.
# A herdr call that fails for any other reason exits 1 and prints no state.

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=_contract.sh
source "$KIT_ROOT/drivers/_contract.sh"
isolate_git

OP="${1:-}"
[[ $# -gt 0 ]] && shift
case "$OP" in
    spawn|prompt|state|output|kill) ;;
    *) echo "usage: drivers/herdr.sh spawn|prompt|state|output|kill ..." >&2; exit "$FLEET_EXIT_USAGE" ;;
esac
fleet_require_caller herdr "$OP"

# shellcheck source=herdr.env
source "$KIT_ROOT/drivers/herdr.env"

# Never let an inherited herdr pane context pick the session.
unset HERDR_SOCKET_PATH HERDR_SESSION HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID

# herdr session names: herdr allows up to 64 characters; this driver also
# keeps them to a safe charset so a handle never needs quoting.
valid_session() {
    [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ && "$1" != "default" ]]
}

SESSION="" PANE="" TERMID=""
if [[ "$OP" != "spawn" ]]; then
    HID="$(fleet_handle_id herdr "${1:-}")"
    SESSION="${HID%%/*}"
    REST="${HID#*/}"
    PANE="${REST%%/*}"
    TERMID="${REST#*/}"
    if [[ "$HID" != */*/* || "$TERMID" == */* ]] || ! valid_session "$SESSION" \
        || [[ ! "$PANE" =~ ^[A-Za-z0-9]+:[A-Za-z0-9]+$ || ! "$TERMID" =~ ^[A-Za-z0-9_]+$ ]]; then
        echo "error: malformed herdr handle '${1:-}' (expected herdr:<session>/<paneId>/<terminalId>)" >&2
        exit "$FLEET_EXIT_USAGE"
    fi
    if [[ "$OP" == "prompt" && $# -lt 2 ]]; then
        echo "usage: drivers/herdr.sh prompt <handle> <text|->" >&2; exit "$FLEET_EXIT_USAGE"
    fi
fi

command -v herdr >/dev/null 2>&1 \
    || { echo "error: herdr not found on PATH (pinned herdr ${HERDR_VERSION}; see computers.md)" >&2; exit 1; }
HERDR_BIN="$(command -v herdr)"

# hx ARGS... — run `herdr --session $SESSION ARGS`. Sets HX_RC, HX_OUT
# (stdout) and HX_CODE (the error code herdr printed as JSON, if any).
# Never exits; callers decide what a code means.
HX_RC=0 HX_OUT="" HX_ERR="" HX_CODE=""
hx() {
    local errf
    errf="$(mktemp "${TMPDIR:-/tmp}/herdr-driver.XXXXXX")"
    HX_RC=0
    HX_OUT="$("$HERDR_BIN" --session "$SESSION" "$@" 2>"$errf")" || HX_RC=$?
    HX_ERR="$(cat "$errf")"
    rm -f "$errf"
    HX_CODE=""
    if [[ $HX_RC -ne 0 ]]; then
        HX_CODE="$(printf '%s\n%s\n' "$HX_ERR" "$HX_OUT" | python3 -c '
import json, re, sys
for line in sys.stdin:
    line = line.strip()
    if not line.startswith("{"):
        continue
    try:
        err = json.loads(line).get("error") or {}
    except Exception:
        continue
    code = re.sub(r"[^A-Za-z0-9_]", "", str(err.get("code") or ""))
    if code:
        print(code)
        break
' || true)"
    fi
}

# hx_fail WHAT — report a failed herdr call and exit 1.
hx_fail() {
    echo "error: herdr $1 failed (exit $HX_RC${HX_CODE:+, $HX_CODE}) in session $SESSION: ${HX_ERR:-$HX_OUT}" >&2
    exit 1
}

# jfields PATH... — print each dotted PATH from the JSON on stdin, one per
# line ('' for null/missing; booleans as true/false; anything not a plain
# word or path-like value is reduced to safe characters).
jfields() {
    python3 -c '
import json, re, sys
d = json.load(sys.stdin)
for path in sys.argv[1:]:
    v = d
    for key in path.split("."):
        v = v.get(key) if isinstance(v, dict) else None
    if v is None:
        print("")
    elif v is True or v is False:
        print("true" if v else "false")
    else:
        print(re.sub(r"[\x00-\x1f]", " ", str(v)))
' "$@"
}

# locate — pane get for the handle's pane. Sets PRESENT=true|false and, when
# present, PANE_WS (its workspace id). When the pane id exists but hosts a
# different terminal, PRESENT stays false and OTHER_NOTE describes what is
# there now. Exits 1 on any other failure.
#
# Why a different terminal is never "ours": after a server restart herdr
# restores panes under their old ids with NEW terminals and, by default
# ([session] resume_agents_on_restore = true), resumes the agent with
# `claude --resume <id>` — without the --model / --permission-mode this
# driver pinned (observed live, 2026-11-12). And the id itself is not proof:
# on restore the workspace counter restarts at max(restored)+1
# (src/workspace.rs reserve_workspace_ids), so a closed id can be issued again.
PRESENT=false PANE_WS="" OTHER_NOTE=""
locate() {
    PRESENT=false PANE_WS="" OTHER_NOTE=""
    hx pane get "$PANE"
    if [[ $HX_RC -ne 0 ]]; then
        case "$HX_CODE" in
            pane_not_found|server_not_running) return 0 ;;
            *) hx_fail "pane get $PANE" ;;
        esac
    fi
    local f
    f="$(jfields result.pane.terminal_id result.pane.workspace_id result.pane.agent \
        result.pane.cwd result.pane.label <<<"$HX_OUT")" \
        || { echo "error: herdr pane get $PANE: unreadable response" >&2; exit 1; }
    if [[ "$(sed -n 1p <<<"$f")" != "$TERMID" ]]; then
        OTHER_NOTE="pane $PANE in session $SESSION now hosts terminal $(sed -n 1p <<<"$f") (label '$(sed -n 5p <<<"$f")', cwd $(sed -n 4p <<<"$f"), agent '$(sed -n 3p <<<"$f")'), not the spawned $TERMID"
        return 0
    fi
    PANE_WS="$(sed -n 2p <<<"$f")"
    PRESENT=true
}

# warn_other — say what now occupies the pane id, when something does.
warn_other() {
    [[ -n "$OTHER_NOTE" ]] || return 0
    {
        echo "warn: the agent herdr:$HID launched is gone; $OTHER_NOTE."
        echo "  If that cwd is this task's worktree, herdr restored the pane after a server restart and may have"
        echo "  resumed the agent WITHOUT its pinned model — an unsanctioned launch. This driver does not touch it"
        echo "  (a pane id alone cannot prove which task owns it); close it by hand after checking:"
        echo "  herdr --session $SESSION pane close $PANE"
    } >&2
}

case "$OP" in
state)
    locate
    if [[ "$PRESENT" != true ]]; then
        warn_other
        herdr_map_state false "" "" ""
        exit 0
    fi
    hx agent get "$PANE"
    if [[ $HX_RC -ne 0 ]]; then
        case "$HX_CODE" in
            agent_not_found|pane_not_found|server_not_running) herdr_map_state false "" "" ""; exit 0 ;;
            *) hx_fail "agent get $PANE" ;;
        esac
    fi
    F="$(jfields result.agent.terminal_id result.agent.agent_status \
        result.agent.screen_detection_skipped result.agent.completion_seq <<<"$HX_OUT")" \
        || { echo "error: herdr agent get $PANE: unreadable response" >&2; exit 1; }
    if [[ "$(sed -n 1p <<<"$F")" != "$TERMID" ]]; then
        herdr_map_state false "" "" ""; exit 0
    fi
    STATUS="$(sed -n 2p <<<"$F" | tr -cd 'A-Za-z_')"
    EXPLICIT="$(sed -n 3p <<<"$F")"
    COMPLETED=false
    [[ -n "$(sed -n 4p <<<"$F")" ]] && COMPLETED=true
    herdr_map_state true "$STATUS" "${EXPLICIT:-false}" "$COMPLETED"
    exit 0
    ;;
output)
    locate
    [[ "$PRESENT" == true ]] || { echo "error: no such herdr pane: herdr:$HID (session $SESSION)" >&2; exit 1; }
    hx pane read "$PANE" --source recent-unwrapped --lines 1000
    [[ $HX_RC -eq 0 ]] || hx_fail "pane read $PANE"
    echo "# herdr:$HID (last 1000 lines, recent-unwrapped)"
    printf '%s\n' "$HX_OUT"
    exit 0
    ;;
prompt)
    TEXT_FILE="$(mktemp "${TMPDIR:-/tmp}/herdr-prompt.XXXXXX")"
    trap 'rm -f "$TEXT_FILE"' EXIT
    if [[ "$2" == "-" ]]; then
        cat > "$TEXT_FILE"            # stdin turn (contract: `-`), never via argv
    else
        printf '%s' "$2" > "$TEXT_FILE"
    fi
    locate
    [[ "$PRESENT" == true ]] || { echo "error: herdr prompt: herdr:$HID is gone (pane or session no longer exists)" >&2; exit 1; }
    hx session list --json
    [[ $HX_RC -eq 0 ]] || hx_fail "session list"
    SOCK="$(python3 -c '
import json, sys
for s in json.load(sys.stdin).get("sessions") or []:
    if s.get("name") == sys.argv[1] and s.get("running"):
        print(s.get("socket_path") or "")
        break
' "$SESSION" <<<"$HX_OUT")" || SOCK=""
    [[ -n "$SOCK" ]] || { echo "error: herdr prompt: session $SESSION is not running" >&2; exit 1; }
    # One request line on the session socket. The text goes file -> python ->
    # socket; it never becomes an argument.
    python3 -c '
import json, socket, sys
sock_path, target, text_file = sys.argv[1:4]
with open(text_file, encoding="utf-8", errors="replace") as fh:
    text = fh.read()
if not text:
    sys.stderr.write("error: herdr prompt: empty turn\n")
    sys.exit(1)
req = (json.dumps({"id": "fleet:agent:prompt", "method": "agent.prompt",
                   "params": {"target": target, "text": text}}) + "\n").encode()
LIMIT = 1024 * 1024   # herdr src/api/server.rs MAX_INITIAL_REQUEST_BYTES
if len(req) > LIMIT:
    sys.stderr.write("error: herdr prompt: the turn encodes to %d bytes; herdr accepts at most %d per socket request. Nothing was sent. Put the material in a file in the worktree and send a short turn that points at it.\n" % (len(req), LIMIT))
    sys.exit(1)
try:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(60)
    s.connect(sock_path)
    s.sendall(req)
    buf = b""
    while not buf.endswith(b"\n"):
        chunk = s.recv(65536)
        if not chunk:
            break
        buf += chunk
    s.close()
except OSError as e:
    sys.stderr.write("error: herdr prompt: socket %s: %s\n" % (sock_path, e))
    sys.exit(1)
try:
    resp = json.loads(buf.decode("utf-8", "replace").strip() or "{}")
except ValueError:
    sys.stderr.write("error: herdr prompt: unreadable socket response: %r\n" % buf[:300])
    sys.exit(1)
err = resp.get("error")
if err or "result" not in resp:
    err = err or {}
    sys.stderr.write("error: herdr prompt: %s: %s\n" % (err.get("code") or "no result", err.get("message") or resp))
    if err.get("code") == "agent_blocked":
        sys.stderr.write("  The agent is waiting at an approval or question; answer it first (herdr session attach <session>).\n")
    sys.exit(1)
' "$SOCK" "$PANE" "$TEXT_FILE" \
        || { echo "error: herdr prompt: turn not delivered to herdr:$HID" >&2; exit 1; }
    exit 0
    ;;
kill)
    locate
    if [[ "$PRESENT" != true ]]; then
        echo "note: herdr:$HID already gone — nothing to stop" >&2
        warn_other
        exit 0
    fi
    # Residual race (accepted, FOLLOWUP-2 #2): the terminal-identity check
    # above (`pane get`) and the close below are two herdr requests. herdr
    # 0.9.5 can only close by pane id (`pane.close` / `plugin.pane.close`
    # take {pane_id}: a public wX:pN id, an alias, or a legacy p_<raw> id —
    # all reissued after a restart), and its socket serves exactly ONE request
    # per connection (src/api/server.rs handle_connection_with_stop), so the
    # check and the close cannot share a connection. If, between the two
    # requests, the session server is stopped, started again, and a new pane
    # is created under this very id (restored panes keep their ids; new ones
    # continue from max(restored)+1, so only an id ABOVE every restored one
    # can be reissued), that new pane is closed. A driver spawn cannot fill
    # that window: a restarted server is foreign to it (refused, unless
    # FLEET_HERDR_ALLOW_FOREIGN_SERVER=1), and a fresh one it starts takes
    # seconds to come up. No locking, by decision.
    # Close OUR pane by id — never the workspace: a workspace close would take
    # any pane another client split into it, even one added a moment ago.
    # herdr removes a workspace by itself when its last pane closes (observed
    # on 0.9.5); one that somehow lingers empty is left alone, not closed.
    hx pane close "$PANE"
    [[ $HX_RC -eq 0 || "$HX_CODE" == "pane_not_found" ]] || hx_fail "pane close $PANE"
    hx workspace get "$PANE_WS"
    if [[ $HX_RC -eq 0 ]]; then
        LEFT="$(jfields result.workspace.pane_count <<<"$HX_OUT")" || LEFT="?"
        echo "note: workspace $PANE_WS still exists with ${LEFT:-?} pane(s) after closing $PANE; left as is" >&2
    elif [[ "$HX_CODE" != "workspace_not_found" ]]; then
        hx_fail "workspace get $PANE_WS"
    fi
    locate
    if [[ "$PRESENT" == true ]]; then
        echo "error: herdr kill: herdr:$HID still exists after close" >&2
        exit 1
    fi
    exit 0
    ;;
esac

# ── spawn ────────────────────────────────────────────────────────────────────
fleet_parse_spawn_args "$@"
CLIENT="$SPAWN_CLIENT" SLUG="$SPAWN_SLUG" TIER="$SPAWN_TIER" SPEC="$SPAWN_SPEC"
REPO="$SPAWN_REPO" BRANCH="$SPAWN_BRANCH" AGENT="$SPAWN_AGENT" MODEL="$SPAWN_MODEL"
SESSION="${FLEET_HERDR_SESSION:-fleet}"
PERM_MODE="${FLEET_HERDR_PERMISSION_MODE:-auto}"

valid_session "$SESSION" || {
    echo "error: FLEET_HERDR_SESSION '$SESSION' is not a usable session name (never 'default'; letters, digits, . _ -)" >&2
    exit "$FLEET_EXIT_USAGE"
}
# dispatch.sh derives the branch from client/slug; refuse rather than report a
# branch it did not create (same rule as drivers/cmux.sh).
if [[ "$BRANCH" != "agent/${CLIENT}-${SLUG}" ]]; then
    echo "error: herdr driver only supports branch agent/${CLIENT}-${SLUG} (dispatch.sh derives it); got $BRANCH" >&2
    exit "$FLEET_EXIT_USAGE"
fi
[[ "$MODEL" =~ ^[A-Za-z0-9._:/-]+$ ]] || { echo "error: model '$MODEL' has unexpected characters" >&2; exit "$FLEET_EXIT_USAGE"; }
case "$AGENT" in
    claudeAgent)
        KIND=claude
        case "$PERM_MODE" in
            auto|default|acceptEdits|plan|dontAsk|bypassPermissions) ;;
            *) echo "error: FLEET_HERDR_PERMISSION_MODE '$PERM_MODE' is not a claude permission mode" >&2; exit "$FLEET_EXIT_USAGE" ;;
        esac
        PERM_ARGS=(--permission-mode "$PERM_MODE")
        ;;
    codex)
        KIND=codex
        # codex has no permission modes; `auto` = sandboxed workspace writes,
        # asking before anything outside them. Unverified in herdr (LYS-699
        # ran no codex); see SUMMARY.
        case "$PERM_MODE" in
            auto)    PERM_ARGS=(--sandbox workspace-write --ask-for-approval on-request) ;;
            default) PERM_ARGS=() ;;
            *) echo "error: FLEET_HERDR_PERMISSION_MODE '$PERM_MODE' has no codex equivalent (auto|default)" >&2; exit "$FLEET_EXIT_USAGE" ;;
        esac
        ;;
    *)
        echo "error: herdr driver: unknown --agent '$AGENT' (claudeAgent -> claude, codex -> codex)" >&2
        exit "$FLEET_EXIT_USAGE"
        ;;
esac
[[ -f "$SPEC" ]] || { echo "error: spec not found: $SPEC" >&2; exit 1; }

# ── preflight (nothing created yet) ──
# Version drift: warn loudly, never refuse (bin/t3-bump.sh check is the hard
# signal, as for T3).
LIVE_VERSION="$("$HERDR_BIN" --version 2>/dev/null | sed -n 's/^herdr //p' | head -1)" || LIVE_VERSION=""
STATUS_JSON="$("$HERDR_BIN" --session "$SESSION" status --json 2>/dev/null)" || STATUS_JSON=""
LIVE_PROTOCOL="" SERVER_RUNNING="" SERVER_VERSION=""
if [[ -n "$STATUS_JSON" ]]; then
    S_FIELDS="$(jfields client.protocol server.running server.version <<<"$STATUS_JSON" 2>/dev/null)" || S_FIELDS=""
    LIVE_PROTOCOL="$(sed -n 1p <<<"$S_FIELDS")"
    SERVER_RUNNING="$(sed -n 2p <<<"$S_FIELDS")"
    SERVER_VERSION="$(sed -n 3p <<<"$S_FIELDS")"
fi
LIVE_SCHEMA="$("$HERDR_BIN" api schema --json 2>/dev/null | shasum -a 256 | cut -d' ' -f1)" || LIVE_SCHEMA=""
if [[ "$LIVE_VERSION" != "$HERDR_VERSION" || "$LIVE_PROTOCOL" != "$HERDR_PROTOCOL" \
      || "$LIVE_SCHEMA" != "$HERDR_SCHEMA_SHA256" ]]; then
    {
        echo "WARNING: HERDR VERSION DRIFT — installed $HERDR_BIN: herdr ${LIVE_VERSION:-unknown}, protocol ${LIVE_PROTOCOL:-unknown}, schema sha256 ${LIVE_SCHEMA:-unknown}"
        echo "  drivers/herdr.env pins herdr ${HERDR_VERSION}, protocol ${HERDR_PROTOCOL}, schema sha256 ${HERDR_SCHEMA_SHA256}."
        echo "  The CLI/socket surface is not stable across versions; this launch may fail or misbehave."
        echo "  Run bin/t3-bump.sh check, then bin/t3-bump.sh herdr-to <version> on a branch. Continuing."
    } >&2
fi

# ── session server ownership ──
OWN_DIR="${FLEET_HERDR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/fleet-herdr}"
OWN_MARKER="$OWN_DIR/${SESSION}.server"

# server_socket — the session socket path herdr reports (status --json).
server_socket() {
    "$HERDR_BIN" --session "$SESSION" status --json 2>/dev/null | jfields server.socket 2>/dev/null || true
}
# file_inode PATH — inode number, '' when missing.
file_inode() {
    python3 -c 'import os,sys
try: print(os.stat(sys.argv[1]).st_ino)
except OSError: print("")' "$1"
}
# proc_start PID — `ps -o lstart=` of a live pid, '' when gone.
proc_start() { ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//' || true; }
proc_is_server() {   # proc_is_server PID — its command line is our session's server
    local cmdline
    cmdline="$(ps -o command= -p "$1" 2>/dev/null || true)"
    [[ " $cmdline " == *" --session $SESSION server "* ]]
}
# The worker credential block (LYS-786) a server was started with is recorded
# in its marker as cred=<this version>; a driver-owned server without the
# current value is refused, never reused (FOLLOWUP-1 #3). Bump the version
# whenever fleet_worker_cred_env changes what a server must carry.
HERDR_CRED_VERSION="lys786-v1"
# write_marker PID GH_DIR — record the server this spawn started, the
# credential-block version and its GH_CONFIG_DIR. Refuses to record a pid
# that is not (or no longer) our session's server, e.g. when a racing server
# won and ours exited.
write_marker() {
    local pid="$1" ghd="$2" start sock ino tmp
    [[ "$pid" =~ ^[0-9]+$ ]] && proc_is_server "$pid" || return 1
    start="$(proc_start "$pid")"; sock="$(server_socket)"
    [[ -n "$start" && -n "$sock" ]] || return 1
    ino="$(file_inode "$sock")"; [[ -n "$ino" ]] || return 1
    mkdir -p "$OWN_DIR" || return 1
    tmp="$(mktemp "$OWN_DIR/.marker.XXXXXX")" || return 1
    printf 'pid=%s\nstart=%s\nsocket=%s\ninode=%s\ncred=%s\nghdir=%s\n' "$pid" "$start" "$sock" "$ino" \
        "$HERDR_CRED_VERSION" "$ghd" > "$tmp" && mv "$tmp" "$OWN_MARKER"
}
# gh_dir_remove PATH — remove a GH_CONFIG_DIR this driver made (FOLLOWUP-1 #6):
# only an absolute path directly under the absolute OWN_DIR named
# <session>.gh-config.XXXXXX, a real directory (not a symlink). Anything else
# is left alone. Never fails the caller.
gh_dir_remove() {
    local d="${1:-}" base
    [[ -n "$d" && "$d" == /* && "$OWN_DIR" == /* && "$OWN_DIR" != / ]] || return 0
    [[ "${d%/*}" == "$OWN_DIR" ]] || return 0
    base="${d##*/}"
    [[ "$base" == "${SESSION}.gh-config."* && "${base#"${SESSION}".gh-config.}" =~ ^[A-Za-z0-9]{6}$ ]] || return 0
    [[ -d "$d" && ! -L "$d" && "$d" != "${HOME:-/}" ]] || return 0
    rm -rf -- "${d:?}" 2>/dev/null || echo "warn: could not remove the old worker GH_CONFIG_DIR $d" >&2
    return 0
}
# marker_field NAME — one field of the ownership marker ('' when absent).
marker_field() { [[ -f "$OWN_MARKER" ]] && sed -n "s/^$1=//p" "$OWN_MARKER" | head -1 || true; }
# server_owned — 0 when the RUNNING server is the one this driver started.
# Sets OWN_WHY to the reason when it is not.
OWN_WHY=""
server_owned() {
    local pid start sock ino
    OWN_WHY=""
    [[ -f "$OWN_MARKER" ]] || { OWN_WHY="no ownership marker ($OWN_MARKER) — this driver did not start it"; return 1; }
    pid="$(sed -n 's/^pid=//p' "$OWN_MARKER")"; start="$(sed -n 's/^start=//p' "$OWN_MARKER")"
    sock="$(sed -n 's/^socket=//p' "$OWN_MARKER")"; ino="$(sed -n 's/^inode=//p' "$OWN_MARKER")"
    if [[ ! "$pid" =~ ^[0-9]+$ ]] || ! proc_is_server "$pid"; then
        OWN_WHY="the recorded server pid ${pid:-?} is gone or is not 'herdr --session $SESSION server' (restarted?)"; return 1
    fi
    if [[ "$(proc_start "$pid")" != "$start" ]]; then
        OWN_WHY="pid $pid has a different start time than recorded (pid reused)"; return 1
    fi
    if [[ "$(server_socket)" != "$sock" || "$(file_inode "$sock")" != "$ino" ]]; then
        OWN_WHY="the session socket is not the one the recorded server created (restarted or replaced)"; return 1
    fi
    return 0
}

# ensure_server — start the session's headless server when it is not running;
# when it is, require that this driver started it (see header).
STARTED_SERVER=0 FOREIGN_SERVER=0
ensure_server() {
    if [[ "$SERVER_RUNNING" == "true" ]]; then
        if server_owned; then
            [[ "$(marker_field cred)" == "$HERDR_CRED_VERSION" ]] && return 0
            {
                echo "LAUNCH REFUSED: herdr session '$SESSION' runs a server this driver started WITHOUT the current worker credential block ($HERDR_CRED_VERSION, LYS-786): its workers would inherit SSH_AUTH_SOCK and miss the push rewrite."
                echo "  Nothing was created (no worktree, no workspace, no agent)."
                echo "  Fix: herdr session stop $SESSION   (ends that session's panes), then re-run the launch — the driver starts"
                echo "  a clean server with the block."
            } >&2
            exit 1
        fi
        if [[ "${FLEET_HERDR_ALLOW_FOREIGN_SERVER:-}" == "1" ]]; then
            FOREIGN_SERVER=1
            {
                echo "WARNING: FOREIGN HERDR SERVER — session '$SESSION' is running a server this driver did not start: $OWN_WHY."
                echo "  Its environment (possibly CLAUDECODE, CMUX_*, tokens from whoever started it) reaches this worker's pane."
                echo "  Proceeding only because FLEET_HERDR_ALLOW_FOREIGN_SERVER=1."
            } >&2
            return 0
        fi
        {
            echo "LAUNCH REFUSED: herdr session '$SESSION' is running a server this driver did not start: $OWN_WHY."
            echo "  Its environment would reach every worker pane. Nothing was created (no worktree, no workspace, no agent)."
            echo "  Fix: herdr session stop $SESSION   (ends that session's panes), then re-run the launch — the driver starts"
            echo "  a clean server. Attaching to a driver-started server afterwards is fine. Override (not recommended):"
            echo "  FLEET_HERDR_ALLOW_FOREIGN_SERVER=1."
        } >&2
        exit 1
    fi
    local clean_path dir i
    clean_path="$(printf '%s' "$PATH" | tr ':' '\n' | grep -v -i cmux | paste -sd: - || true)"
    local -a keep=(HOME="$HOME" PATH="${clean_path:-/usr/bin:/bin:/usr/sbin:/sbin}"
                   SHELL="${SHELL:-/bin/zsh}" LANG="${LANG:-en_US.UTF-8}")
    local v
    for v in USER LOGNAME LC_ALL TMPDIR XDG_CONFIG_HOME XDG_STATE_HOME HERDR_CONFIG_PATH; do
        [[ -n "${!v:-}" ]] && keep+=("$v=${!v}")
    done
    # The worker credential block (LYS-786): every pane of this server is a
    # worker, so the server gets no SSH_AUTH_SOCK (dropped from the list
    # above) and no GitHub token (never in it), plus GIT_TERMINAL_PROMPT=0, no
    # git credential helper, every push rewritten to a helper that does not
    # exist, and an empty private GH_CONFIG_DIR. A driver-owned server without
    # the current block (marker cred=) is refused above, never reused. The
    # pane's login shell can still re-export variables from the user's rc files.
    # One fresh directory per server start, in the driver's own state dir. The
    # previous driver-started server is stopped (we are starting one), so its
    # recorded directory goes first (FOLLOWUP-1 #6).
    gh_dir_remove "$(marker_field ghdir)"
    local ghd=""
    if mkdir -p "$OWN_DIR"; then
        ghd="$(umask 077 && mktemp -d "$OWN_DIR/${SESSION}.gh-config.XXXXXX" 2>/dev/null)" || ghd=""
        [[ -n "$ghd" ]] && { ghd="$(fleet_worker_gh_dir "$ghd")" || ghd=""; }
    fi
    if [[ -z "$ghd" ]]; then
        echo "error: herdr session '$SESSION': could not create an empty private GH_CONFIG_DIR under $OWN_DIR for the workers. Nothing was created; the server was not started." >&2
        exit 1
    fi
    fleet_worker_cred_env "$ghd"
    keep+=("${FLEET_WORKER_ENV_SET[@]}")
    dir="$HOME"
    # The whole background subshell gets /dev/null on 0/1/2 and execs the
    # server: nothing may keep launch-worker.sh's stdout pipe (its $(...)
    # capture of this driver) open after spawn returns.
    ( cd "$dir" && exec env -i "${keep[@]}" nohup "$HERDR_BIN" --session "$SESSION" server ) \
        </dev/null >/dev/null 2>&1 &
    local server_pid=$!     # the exec chain keeps the pid: this IS the server
    STARTED_SERVER=1
    for i in $(seq 1 60); do
        if "$HERDR_BIN" --session "$SESSION" status --json 2>/dev/null \
            | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin)["server"]["running"] else 1)' 2>/dev/null; then
            SERVER_VERSION="$("$HERDR_BIN" --session "$SESSION" status --json 2>/dev/null | jfields server.version 2>/dev/null || true)"
            if ! write_marker "$server_pid" "$ghd"; then
                gh_dir_remove "$ghd"
                echo "error: herdr session '$SESSION': a server is running but it is not the one this spawn started (pid $server_pid) — another start raced this one. Nothing else was created; re-run the launch." >&2
                exit 1
            fi
            return 0
        fi
        sleep 0.25
    done
    gh_dir_remove "$ghd"     # the start failed: its directory goes with it
    return 1
}
if ! ensure_server; then
    echo "error: herdr session '$SESSION': headless server did not come up within 15 s ('herdr --session $SESSION server'). Nothing else was created; see ~/.config/herdr/herdr-server.log." >&2
    exit 1
fi
if [[ -n "$SERVER_VERSION" && "$SERVER_VERSION" != "$HERDR_VERSION" ]]; then
    echo "WARNING: HERDR SERVER DRIFT — session '$SESSION' server runs herdr ${SERVER_VERSION}, pin is ${HERDR_VERSION}. Stopping the session ends its panes; do it between dispatches (herdr session stop $SESSION). Continuing." >&2
fi
SERVER_NOTE="running (driver-started)"
[[ $STARTED_SERVER -eq 1 ]] && SERVER_NOTE="started by this spawn (headless)"
[[ $FOREIGN_SERVER -eq 1 ]] && SERVER_NOTE="FOREIGN, reused under FLEET_HERDR_ALLOW_FOREIGN_SERVER=1"

# Agent name: unique among live agents in the session, or `agent start` fails
# after the worktree and workspace exist. Check now, before anything is cut.
AGENT_NAME="$(herdr_agent_name "$CLIENT" "$SLUG")"
hx agent get "$AGENT_NAME"
if [[ $HX_RC -eq 0 ]]; then
    TAKEN_PANE="$(jfields result.agent.pane_id <<<"$HX_OUT" 2>/dev/null || true)"
    echo "LAUNCH REFUSED: herdr session '$SESSION' already has a live agent named '$AGENT_NAME' (pane ${TAKEN_PANE:-?}). Nothing was created. Kill that worker first, or use another task slug." >&2
    exit 1
elif [[ "$HX_CODE" != "agent_not_found" ]]; then
    hx_fail "agent get $AGENT_NAME (name check)"
fi

# ── worktree ──
DISPATCH_ERR="$(mktemp "${TMPDIR:-/tmp}/herdr-dispatch.XXXXXX")"
trap 'rm -f "$DISPATCH_ERR"' EXIT
BRANCH_BEFORE=0
git -C "$REPO" show-ref --verify --quiet "refs/heads/$BRANCH" && BRANCH_BEFORE=1
set +e
WT_PATH="$("$KIT_ROOT/bin/dispatch.sh" "$REPO" "$CLIENT" "$SLUG" 2>"$DISPATCH_ERR")"
RC=$?
set -e
cat "$DISPATCH_ERR" >&2
if [[ $RC -ne 0 || -z "$WT_PATH" ]]; then
    if [[ $BRANCH_BEFORE -eq 0 ]] && git -C "$REPO" show-ref --verify --quiet "refs/heads/$BRANCH"; then
        # dispatch.sh failed AFTER `git worktree add` (e.g. its `mkdir -p
        # .agent` hit a dangling .agent symlink from the base commit).
        echo "LAUNCH FAILED: bin/dispatch.sh exited $RC after creating branch $BRANCH — its worktree probably exists too (git -C $REPO worktree list; bin/closeout.sh removes it). No herdr workspace, no agent. Session '$SESSION' server: $SERVER_NOTE." >&2
    else
        echo "LAUNCH FAILED: bin/dispatch.sh exited $RC — no worktree, no herdr workspace, no agent. Session '$SESSION' server: $SERVER_NOTE." >&2
    fi
    exit 1
fi
BASE_LINE="$(sed -n 's/^base: //p' "$DISPATCH_ERR" | tail -1)"

HANDLE=""
# spawn_fail WHAT — after the worktree exists: say exactly what exists and
# what does not, keep whatever handle exists on stdout, exit 1.
spawn_fail() {
    [[ -n "$HANDLE" ]] && echo "handle: $HANDLE"
    echo "worktree: $WT_PATH"
    echo "branch: $BRANCH"
    {
        echo "LAUNCH FAILED: $1"
        echo "  exists:  worktree $WT_PATH on branch $BRANCH (bin/closeout.sh removes it)"
        echo "  exists:  herdr session '$SESSION' server ($SERVER_NOTE)"
        if [[ -n "${WS_ID:-}" ]]; then
            echo "  exists:  herdr workspace $WS_ID (pane ${PANE:-?}) labelled ${CLIENT}/${SLUG}"
            echo "  agent:   ${AGENT_NOTE:-not started}"
            echo "  Stop it with: bin/fleet-ctl.sh kill $HANDLE   (worktree stays)"
        else
            echo "  missing: herdr workspace and agent (never created)"
        fi
    } >&2
    exit 1
}

# The worktree's content comes from the repo's base commit, so `.agent` or
# `.agent/SPEC.md` may be a committed symlink; writing through it could
# overwrite a file outside this worktree (another task's spec). Refuse
# symlinks and non-directories; replace a regular SPEC.md via temp + rename
# inside .agent/ (rename replaces the entry, never follows it).
AGENT_DIR="$WT_PATH/.agent"
if [[ -L "$AGENT_DIR" ]]; then
    spawn_fail "$AGENT_DIR is a symlink (committed in the repo's base) — refusing to write the spec through it; nothing was written"
elif [[ -e "$AGENT_DIR" && ! -d "$AGENT_DIR" ]]; then
    spawn_fail "$AGENT_DIR exists and is not a directory — refusing to write the spec"
fi
[[ -d "$AGENT_DIR" ]] || mkdir "$AGENT_DIR" || spawn_fail "could not create $AGENT_DIR"
if [[ -L "$AGENT_DIR/SPEC.md" ]]; then
    spawn_fail "$AGENT_DIR/SPEC.md is a symlink (committed in the repo's base) — refusing to write the spec through it; nothing was written"
elif [[ -e "$AGENT_DIR/SPEC.md" && ! -f "$AGENT_DIR/SPEC.md" ]]; then
    spawn_fail "$AGENT_DIR/SPEC.md exists and is not a regular file — refusing to write the spec"
fi
SPEC_TMP="$(mktemp "$AGENT_DIR/.SPEC.md.XXXXXX")" || spawn_fail "could not create a temp file in $AGENT_DIR"
if ! cp "$SPEC" "$SPEC_TMP" || ! mv -f "$SPEC_TMP" "$AGENT_DIR/SPEC.md"; then
    rm -f "$SPEC_TMP"
    spawn_fail "could not write the spec to $AGENT_DIR/SPEC.md"
fi

# ── herdr workspace + pane ──
WS_ID="" AGENT_NOTE=""
hx workspace create --cwd "$WT_PATH" --label "${CLIENT}/${SLUG}" --no-focus
[[ $HX_RC -eq 0 ]] || spawn_fail "herdr workspace create failed (exit $HX_RC${HX_CODE:+, $HX_CODE}): ${HX_ERR:-$HX_OUT}"
W="$(jfields result.workspace.workspace_id result.root_pane.pane_id result.root_pane.terminal_id <<<"$HX_OUT")" \
    || spawn_fail "herdr workspace create returned an unreadable response"
WS_ID="$(sed -n 1p <<<"$W")" PANE="$(sed -n 2p <<<"$W")" TERMID="$(sed -n 3p <<<"$W")"
if [[ ! "$PANE" =~ ^[A-Za-z0-9]+:[A-Za-z0-9]+$ || ! "$TERMID" =~ ^[A-Za-z0-9_]+$ ]]; then
    spawn_fail "herdr workspace create reported pane '$PANE' / terminal '$TERMID', not usable as a handle"
fi
HANDLE="herdr:${SESSION}/${PANE}/${TERMID}"
hx pane rename "$PANE" "${CLIENT}/${SLUG}"
[[ $HX_RC -eq 0 ]] || echo "warn: herdr pane rename $PANE failed (${HX_CODE:-exit $HX_RC}); continuing — the workspace carries the name" >&2

# ── agent ──
# AGENT_NAME (herdr_agent_name, checked for collisions above) is display
# only — every later call uses the pane id.

PREAMBLE="You are the fleet worker for ${CLIENT}/${SLUG} (tier ${TIER}) on branch ${BRANCH}, in the worktree ${WT_PATH}. .agent/SPEC.md is your spec: read all of it now and follow it to the end."
# herdr types the command line into the pane shell; keep it well under the
# macOS canonical line limit (1024 bytes).
CMD_BYTES=$(( ${#KIND} + ${#MODEL} + ${#PREAMBLE} + 120 ))
if (( CMD_BYTES > 900 )); then
    PREAMBLE="You are a fleet worker on branch ${BRANCH}. .agent/SPEC.md is your spec: read all of it now and follow it to the end."
fi
if [[ "$KIND" == codex ]]; then
    AGENT_ARGS=(--model "$MODEL" "${PERM_ARGS[@]+"${PERM_ARGS[@]}"}" "$PREAMBLE")
else
    AGENT_ARGS=(--model "$MODEL" "${PERM_ARGS[@]}" "$PREAMBLE")
fi

# A fresh pane's shell may still be starting: herdr refuses with
# agent_pane_busy / agent_pane_unavailable before typing anything, so retry
# those briefly. Any other refusal is final.
for _ in $(seq 1 20); do
    hx agent start "$AGENT_NAME" --kind "$KIND" --pane "$PANE" --timeout 60000 -- "${AGENT_ARGS[@]}"
    case "$HX_CODE" in
        agent_pane_busy|agent_pane_unavailable) sleep 0.5 ;;
        *) break ;;
    esac
done
START_NOTE="ready"
if [[ $HX_RC -ne 0 ]]; then
    START_CODE="$HX_CODE" START_ERR="${HX_ERR:-$HX_OUT}"
    # agent_not_ready right after typing = herdr saw the agent but it is
    # blocked during startup (folder-trust dialog, or a permission prompt for
    # the first tool call). That is a needs-input worker, not a failed launch.
    hx agent get "$PANE"
    AG_STATUS="" AG_TERM=""
    if [[ $HX_RC -eq 0 ]]; then
        AG="$(jfields result.agent.agent_status result.agent.terminal_id <<<"$HX_OUT")" || AG=""
        AG_STATUS="$(sed -n 1p <<<"$AG")" AG_TERM="$(sed -n 2p <<<"$AG")"
    fi
    if [[ "$START_CODE" == "agent_not_ready" && "$AG_STATUS" == "blocked" && "$AG_TERM" == "$TERMID" ]]; then
        START_NOTE="BLOCKED at startup — waiting on a human (folder-trust dialog or permission prompt)"
        echo "WARNING: herdr agent $AGENT_NAME started but is blocked at startup (state reads 'blocked'). Answer it in herdr (herdr session attach $SESSION); the opening prompt runs after that." >&2
    else
        if [[ -n "$AG_STATUS" ]]; then
            AGENT_NOTE="herdr sees a $KIND agent in the pane (status $AG_STATUS) but the start was not confirmed — HALF-STARTED"
        else
            AGENT_NOTE="no agent detected in the pane (the command line may have been typed into its shell)"
        fi
        spawn_fail "herdr agent start ($KIND in $PANE) failed (${START_CODE:-exit 1}): $START_ERR"
    fi
fi

echo "handle: $HANDLE"
echo "worktree: $WT_PATH"
echo "branch: $BRANCH"
[[ -n "$BASE_LINE" ]] && echo "base: $BASE_LINE"
echo "model: ${AGENT}/${MODEL} (herdr kind $KIND, ${PERM_ARGS[*]:-no permission flags}; pinned)"
echo "session: $SESSION (server $SERVER_NOTE; workspace $WS_ID, pane $PANE, agent $AGENT_NAME: $START_NOTE; attach: herdr session attach $SESSION)"
exit 0
