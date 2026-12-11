#!/usr/bin/env bash
#
# drivers/rex-status.sh — Claude Code hook that makes a fleet worker running in
# Rex report its state with ONE OSC 7501 report (Rex's Program Status
# Protocol, https://www.superlogical.com/rex/docs/build/program-status) per
# call (LYS-725). Wired by drivers/rex-claude-settings.json, which
# drivers/rex.sh passes to `claude --settings` for each worker it launches;
# nothing global is edited.
#
# Usage (as a hook; the event JSON arrives on stdin):
#   rex-status.sh working       UserPromptSubmit, PreToolUse, PostToolUse,
#                               PostToolUseFailure, PermissionDenied,
#                               ElicitationResult            -> working
#   rex-status.sh permission    PermissionRequest            -> blocked, kind=permission,
#                                                               msg "Permission needed: <tool>"
#   rex-status.sh notify        Notification (permission_prompt, elicitation_dialog,
#                               elicitation_url_dialog, agent_needs_input)
#                                                            -> blocked, kind=permission for
#                                                               permission_prompt else question,
#                                                               msg = the notification text
#   rex-status.sh elicitation   Elicitation (an MCP server asks for input)
#                                                            -> blocked, kind=question
#   rex-status.sh stop          Stop -> done, msg = first line of the last reply; but
#                               `working` when background_tasks is non-empty (the
#                               session is paused waiting for its own work, not done)
#   rex-status.sh stop-failure  StopFailure (API error ended the turn) -> error,
#                               msg = `class=<token> ` + the error type and text
#
# The class token (LYS-794 FOLLOWUP-1) is decided from the event's STRUCTURED
# fields only — `error` (Claude Code's error type) and `error_details` — never
# from last_assistant_message, and it sits at the very START of the message so
# the 200-character cut can never remove it. drivers/rex.sh retries only on a
# transient token. Tokens: rate-limit (type rate_limit), overloaded (type
# overloaded / overloaded_error, or server_error with status 529), unavailable
# (server_error with 502 / 503 / 504), network (a connection / timeout type),
# and `other` for everything else: either field missing, empty or not a
# string; an unknown type; a 4xx/5xx status in the details that disagrees with
# the type (e.g. rate_limit with 401 / 403); or details naming quota, credit,
# billing, payment, subscription, an account limit, usage / spend limits,
# policy, guardrail, moderation, safety, a refusal, authentication, an API
# key, permission or forbidden; or a usage / plan window that does not clear
# in seconds (hourly, daily, weekly, monthly, 5-hour, "limit reached",
# "limit will reset", "resets at", plan, upgrade, a wait over 120 s in the
# details or a numeric retry_after / retry-after field over 120). The list
# is NEVER_RETRY below. Never-retry signals win over transient ones.
#
# Where the bytes go. A hook runs WITHOUT a controlling terminal and with its
# stdout captured by Claude Code (stdout is even read back as context for some
# events), and Claude Code's own `terminalSequence` output field allowlists
# OSC 0/1/2/9/99/777 only — not 7501 (code.claude.com/docs/en/hooks.md, "Emit
# terminal notifications"). So drivers/rex.sh starts the agent through
#   /bin/sh -c 'FLEET_REX_TTY=$(tty) ... exec "$@"'
# inside the Rex terminal, and this script writes the report to that pty path
# by name. Proven live (SUMMARY.md): a process in its own session with stdio
# not on the terminal updates the block's program_status this way.
#
# Inert outside a fleet worker: when FLEET_REX_TTY is unset, empty, not a
# /dev/ttysN or /dev/pts/N path, not a character device or not writable, it
# does nothing. It never prints on stdout or stderr and always exits 0, so it
# can never block, alter or fail a Claude Code event.

# Never let a failure here reach Claude Code.
set +e

tty_path="${FLEET_REX_TTY:-}"
case "$tty_path" in
    /dev/ttys[0-9]*|/dev/pts/[0-9]*) ;;
    *) exit 0 ;;
esac
[[ "$tty_path" =~ ^/dev/(ttys[0-9]+|pts/[0-9]+)$ && -c "$tty_path" && -w "$tty_path" ]] || exit 0

mode="${1:-}"
APP=claude-code

# emit STATE [KIND] [MSG_B64] — the one OSC 7501 report, ST-terminated.
emit() {
    local body="state=$1"
    [[ -n "${2:-}" ]] && body="${body}:kind=$2"
    body="${body}:app=${APP}"
    [[ -n "${3:-}" ]] && body="${body}:msg=$3"
    printf '\033]7501;%s\033\\' "$body" > "$tty_path" 2>/dev/null
}

case "$mode" in
    working)
        [[ -t 0 ]] || cat >/dev/null 2>&1
        emit working
        exit 0
        ;;
    permission|notify|elicitation|stop|stop-failure) ;;
    *) exit 0 ;;
esac

# The other modes read the event JSON. python3 prints "STATE KIND B64MSG"
# (KIND / B64MSG may be "-"); anything unreadable -> nothing is written.
[[ -t 0 ]] && exit 0
line="$(python3 -c '
import base64, json, sys, unicodedata
mode = sys.argv[1]
try:
    ev = json.load(sys.stdin)
except Exception:
    sys.exit(0)
if not isinstance(ev, dict):
    sys.exit(0)
def clean(text, limit=200):
    # One line, no control characters (the protocol refuses U+0000-001F,
    # U+007F, U+0080-009F), and no invisible format characters (bidi
    # overrides etc.); at most `limit` code points, <= 2048 UTF-8 bytes.
    text = str(text or "")
    out = []
    for ch in text:
        o = ord(ch)
        if o < 0x20 or 0x7F <= o <= 0x9F or unicodedata.category(ch) == "Cf":
            out.append(" ")
        else:
            out.append(ch)
    s = " ".join("".join(out).split())
    if len(s) > limit:
        s = s[: limit - 1] + "…"
    while len(s.encode()) > 2048:
        s = s[:-1]
    return s
def b64(s):
    return base64.b64encode(s.encode()).decode() if s else "-"
state, kind, msg = None, "-", ""
if mode == "permission":
    state, kind = "blocked", "permission"
    msg = "Permission needed: " + clean(ev.get("tool_name") or "a tool", 120)
elif mode == "notify":
    nt = ev.get("notification_type") or ""
    if nt == "permission_prompt":
        state, kind = "blocked", "permission"
    elif nt in ("elicitation_dialog", "elicitation_url_dialog", "agent_needs_input"):
        state, kind = "blocked", "question"
    else:
        sys.exit(0)        # idle_prompt, auth_*, ... must not overwrite done/working
    msg = clean(ev.get("message") or ev.get("title") or nt)
elif mode == "elicitation":
    state, kind = "blocked", "question"
    srv = clean(ev.get("mcp_server_name") or "", 60)
    text = clean(ev.get("message") or "", 120)
    msg = ("MCP server " + srv if srv else "An MCP server") + " asks for input" + (": " + text if text else "")
elif mode == "stop":
    tasks = ev.get("background_tasks") or []
    if isinstance(tasks, list) and tasks:
        state, msg = "working", "Waiting on %d background task(s)" % len(tasks)
    else:
        last = str(ev.get("last_assistant_message") or "").strip().splitlines()
        state, msg = "done", clean(last[0] if last else "Turn finished")
elif mode == "stop-failure":
    import re
    # The never-retry list, in one place: matched on the details after
    # lowercasing and turning every run outside a-z 0-9 into one space.
    NEVER_RETRY = (r"\b(quotas?|credits?|billing|payments?|invoices?|subscriptions?|accounts?|usage limits?|"
                   r"spend(ing)? limits?|polic(y|ies)|guardrails?|moderat(ion|ed)|content filter(ed)?|safety|"
                   r"refus(al|als|ed|es)|unauthori[sz]ed|authentication|authori[sz]ation|api key|permissions?|forbidden|"
                   r"hourly|daily|weekly|monthly|5 hours?|limit reached|limit will reset|resets? at|plans?|upgrade|"
                   r"(try again|retry) in [0-9]+ ?(h|hrs?|hours?|d|days?))\b")
    MAX_WAIT = 120
    def error_class(etype, details):
        if not isinstance(etype, str) or not isinstance(details, str):
            return "other"
        t = re.sub(r"[^a-z0-9]+", "_", etype.lower()).strip("_")
        d = " " + re.sub(r"[^a-z0-9]+", " ", details.lower()) + " "
        if not t or not d.strip():
            return "other"
        if re.search(NEVER_RETRY, d):
            return "other"
        # A wait longer than MAX_WAIT seconds is a usage window, not a blip.
        for n, unit in re.findall(r"\b(?:retry|try again)(?: after| in)? ([0-9]{1,9}) ?(s|secs?|seconds?|m|mins?|minutes?|h|hrs?|hours?|d|days?)?\b", d):
            mult = {"m": 60, "h": 3600, "d": 86400}.get(unit[:1], 1)
            if int(n) * mult > MAX_WAIT:
                return "other"
        for key in ("retry_after", "retry-after"):
            ra = ev.get(key)
            if isinstance(ra, (int, float)) and not isinstance(ra, bool) and ra > MAX_WAIT:
                return "other"
        statuses = set(re.findall(r"\b[45][0-9][0-9]\b", d))
        network = ("connection_error", "api_connection_error", "network_error", "timeout", "api_timeout", "request_timeout")
        if t == "rate_limit":
            tok, allowed = "rate-limit", {"429"}
        elif t in ("overloaded", "overloaded_error"):
            tok, allowed = "overloaded", {"529"}
        elif t in network:
            tok, allowed = "network", {"408", "504"}
        elif t == "server_error":
            if statuses == {"529"}:
                return "overloaded"
            if statuses and statuses <= {"502", "503", "504"}:
                return "unavailable"
            return "other"
        else:
            return "other"
        return tok if statuses <= allowed else "other"
    klass = error_class(ev.get("error"), ev.get("error_details"))
    err = clean(ev.get("error") or "unknown", 40)
    detail = clean(ev.get("last_assistant_message") or ev.get("error_details") or "", 150)
    state, msg = "error", ("class=" + klass + " API error " + err + (": " + detail if detail else ""))
if state:
    print(state, kind, b64(msg))
' "$mode" 2>/dev/null)"
[[ -n "$line" ]] || exit 0
read -r st kd mb <<<"$line"
[[ "$st" =~ ^(working|blocked|done|error)$ ]] || exit 0
[[ "$kd" == "-" ]] && kd=""
[[ "$mb" == "-" ]] && mb=""
[[ -z "$kd" || "$kd" =~ ^(permission|question|auth)$ ]] || exit 0
[[ -z "$mb" || "$mb" =~ ^[A-Za-z0-9+/=]+$ ]] || exit 0
emit "$st" "$kd" "$mb"
exit 0
