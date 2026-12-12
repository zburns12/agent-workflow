#!/usr/bin/env bash
#
# hq/selftest.sh — self-test for Lysten HQ (LYS-805). Everything is synthetic:
# a throwaway task ledger (FLEET_TASK_DIR), the mock driver, stub kit scripts,
# and — for the Rex part — a PRIVATE `rex server run` on its own socket and
# state directory that the test starts and stops. It never touches the real
# ledger, the machine's Rex server, a Rex app, or any worker.
#
#   hq/selftest.sh            all parts; the Rex part is skipped (and says so)
#                             when no usable rex CLI is found
#   HQ_TEST_REX_BIN=/path/rex use this rex CLI for the Rex part
#
# Exit 0 when every check passed; 1 otherwise. The last line is the tally.

set -u

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HQ="$KIT/bin/hq.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/hq-selftest.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
SERVER_PID=""
PASS=0; FAIL=0; SKIP=0

cleanup() {
    if [[ -n "$SERVER_PID" ]]; then
        kill "$SERVER_PID" 2>/dev/null
        wait "$SERVER_PID" 2>/dev/null
    fi
    rm -rf "$T"
}
trap cleanup EXIT

ok()   { PASS=$((PASS + 1)); echo "ok:   $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL: $1"; [[ -n "${2:-}" ]] && printf '%s\n' "$2" | head -20 | sed 's/^/      /'; }
skip() { SKIP=$((SKIP + 1)); echo "skip: $1"; }
# check NAME CONDITION-RC [DETAIL]
check() { if [[ "$2" -eq 0 ]]; then ok "$1"; else bad "$1" "${3:-}"; fi; }
has()  { [[ "$1" == *"$2"* ]]; }

# A clean environment: no caller's Rex location, ledger, or HQ settings.
unset REX_SESSION REX_BLOCK REX_SERVER REX_CLIENT FLEET_REX_SERVER FLEET_REX_BIN FLEET_BACKEND
unset HQ_REX_BIN HQ_REX_SERVER HQ_REX_CLIENT HQ_KIT_ROOT HQ_SHOW_RESTRICTED HQ_INTERVAL HQ_STATE_TIMEOUT
export FLEET_TASK_DIR="$T/ledger" FLEET_MOCK_DIR="$T/mock" FLEET_INBOX="$T/inbox" NO_COLOR=1
export FLEET_ACTOR_KIND=engineering-agent
mkdir -p "$FLEET_MOCK_DIR" "$FLEET_INBOX"

ft() { "$KIT/bin/fleet-task.sh" "$@" --owner hq-selftest >/dev/null 2>"$T/ft.err" || { echo "selftest: fleet-task.sh $* failed: $(cat "$T/ft.err")" >&2; exit 1; }; }
# claim CLIENT SLUG ISSUE CLASS [HANDLE]
claim() {
    ft claim --client "$1" --slug "$2" --issue "$3" --class "$4" --tier T2 --harness claude --provider anthropic \
        --model claude-sonnet-5-5 --branch "agent/$1-$2"
    [[ -n "${5:-}" ]] && ft launched "$1/$2" --handle "$5" --worktree "$T/wt/$2" --branch "agent/$1-$2" --base -
    return 0
}
mockstate() { mkdir -p "$FLEET_MOCK_DIR/$1"; echo "$2" > "$FLEET_MOCK_DIR/$1/state"; }
if command -v sha256sum >/dev/null 2>&1; then SHA_CMD=(sha256sum); else SHA_CMD=(shasum -a 256); fi
tree_sum() { (cd "$1" && find . -type f ! -name .gate -print0 | sort -z | xargs -0 "${SHA_CMD[@]}" 2>/dev/null; find . | sort) | "${SHA_CMD[@]}"; }
snap() { "$HQ" status --json > "$T/snap.json" 2>"$T/snap.err"; }
# q PYTHON-EXPR over the snapshot `s` and task map `t`; prints the value
q() { python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); t={x["task"]:x for x in s["tasks"]}; print(eval(sys.argv[2]))' "$T/snap.json" "$1" 2>&1; }

echo "== 1. adapter: synthetic ledger, mock backend"
snap; check "an absent ledger reads as empty, ledger_ok" "$(if [[ "$(q 's["ledger_ok"], len(s["tasks"])')" == "(True, 0)" ]]; then echo 0; else echo 1; fi)" "$(cat "$T/snap.json" "$T/snap.err")"
check "reading an absent ledger does not create it" "$(if [[ ! -e "$FLEET_TASK_DIR" ]]; then echo 0; else echo 1; fi)"

claim fleet a-blocked  LYS-9001 internal mock:w.a;  mockstate w.a blocked
claim fleet b-working  LYS-9002 internal mock:w.b;  mockstate w.b working
claim fleet c-review   LYS-9003 internal mock:w.c;  mockstate w.c "done"
ft phase fleet/c-review verifying; ft phase fleet/c-review in-review
ft evidence fleet/c-review pr https://github.com/example/repo/pull/7
claim fleet d-claimed  LYS-9004 internal mock:w.d;  mockstate w.d "done"; : > "$FLEET_INBOX/fleet--d-claimed.finished"
claim fleet e-dead     LYS-9005 internal mock:w.gone
claim fleet f-nohandle LYS-9006 internal
claim abs   g-gates    LYS-9007 client-confidential mock:w.g; mockstate w.g working; : > "$FLEET_INBOX/abs--g-gates.gates-failed"
claim abs   h-secret   LYS-9008 restricted mock:w.h; mockstate w.h working
claim fleet i-unknown  LYS-9009 internal mock:..
claim fleet j-closed   LYS-9010 internal mock:w.j; ft phase fleet/j-closed abandoned

BEFORE="$(tree_sum "$FLEET_TASK_DIR"; tree_sum "$FLEET_MOCK_DIR"; tree_sum "$FLEET_INBOX")"
snap
check "status --json exits 0 on a readable ledger" $?
check "schema 2, nine open tasks (the abandoned one is not listed)" "$(if [[ "$(q 's["schema"], len(s["tasks"])')" == "(2, 9)" ]]; then echo 0; else echo 1; fi)" "$(q 'sorted(t)')"
exp() { check "$1" "$(if [[ "$(q "$2")" == "$3" ]]; then echo 0; else echo 1; fi)" "got: $(q "$2")"; }
exp "blocked worker: rank 0"                    't["fleet/a-blocked"]["worker"], t["fleet/a-blocked"]["rank"]' "('blocked', 0)"
exp "working worker: rank 2, phase kept apart"  't["fleet/b-working"]["worker"], t["fleet/b-working"]["phase"], t["fleet/b-working"]["rank"]' "('working', 'dispatched', 2)"
exp "in-review with a PR: review ready, rank 1" 't["fleet/c-review"]["phase"], t["fleet/c-review"]["review"], t["fleet/c-review"]["rank"]' "('in-review', 'ready', 1)"
exp "done + finished marker: claimed, rank 1"   't["fleet/d-claimed"]["review"], t["fleet/d-claimed"]["marker"], t["fleet/d-claimed"]["rank"]' "('claimed', 'finished', 1)"
exp "missing worker while dispatched: dead, 0"  't["fleet/e-dead"]["worker"], t["fleet/e-dead"]["rank"]' "('dead', 0)"
exp "no handle in the ledger: no-handle, 0"     't["fleet/f-nohandle"]["worker"], t["fleet/f-nohandle"]["rank"]' "('no-handle', 0)"
exp "gates-failed marker: rank 0"               't["abs/g-gates"]["review"], t["abs/g-gates"]["rank"], t["abs/g-gates"]["class"]' "('gates-failed', 0, 'client-confidential')"
exp "failed state read: unknown, rank 0"        't["fleet/i-unknown"]["worker"], t["fleet/i-unknown"]["rank"]' "('unknown', 0)"
exp "harness / model / issue from the record"   't["fleet/b-working"]["harness"], t["fleet/b-working"]["model"], t["fleet/b-working"]["issue"]' "('claude', 'claude-sonnet-5-5', 'LYS-9002')"
exp "attention-first order"                     '[x["rank"] for x in s["tasks"]] == sorted(x["rank"] for x in s["tasks"])' "True"
exp "clean rows carry no error"                 'sorted(set(x["error"] for x in s["tasks"]))' "['']"
exp "age comes from the ledger's updated time"  'all(isinstance(x["age_seconds"], int) and 0 <= x["age_seconds"] < 600 for x in s["tasks"])' "True"
AFTER="$(tree_sum "$FLEET_TASK_DIR"; tree_sum "$FLEET_MOCK_DIR"; tree_sum "$FLEET_INBOX")"
check "a read changes nothing: ledger, backend state and inbox are byte-identical" "$(if [[ "$BEFORE" == "$AFTER" ]]; then echo 0; else echo 1; fi)"

TXT="$(COLUMNS=160 "$HQ" status 2>&1)"
check "table: groups in order" "$(if python3 -c 'import sys; x=sys.argv[1]; a=[x.index(g) for g in ("NEEDS ATTENTION (","REVIEW (","WORKING (")]; sys.exit(0 if a==sorted(a) else 1)' "$TXT"; then echo 0; else echo 1; fi)" "$TXT"
check "table: a restricted task's slug is not shown" "$(if ! has "$TXT" h-secret && has "$TXT" "abs/(restricted)"; then echo 0; else echo 1; fi)" "$TXT"
TXT2="$(HQ_SHOW_RESTRICTED=1 "$HQ" status 2>&1)"
check "table: HQ_SHOW_RESTRICTED=1 shows it" "$(if has "$TXT2" h-secret; then echo 0; else echo 1; fi)"
PJ="$("$HQ" pick --json 2>/dev/null)"
pj() { python3 -c 'import json,sys; d=json.loads(sys.argv[1]); i={x["id"]:x for x in d["items"]}; print(eval(sys.argv[2]))' "$PJ" "$1" 2>&1; }
check "pick --json: one line starting {\"hq\":, every open task, in the table's order" "$(if [[ "$(printf '%s\n' "$PJ" | wc -l | tr -d ' ')" == 1 && "$PJ" == '{"hq": "pick"'* && "$(pj 'd["ok"], [x["id"] for x in d["items"]]')" == "(True, $(q '[x["task"] for x in s["tasks"]]'))" ]]; then echo 0; else echo 1; fi)" "$PJ"
check "pick --json: attention rows are marked, a restricted slug is masked, mock rows say they cannot be focused" "$(if [[ "$(pj 'i["fleet/a-blocked"]["detail"], i["abs/h-secret"]["title"], i["fleet/b-working"]["focusable"], "no Rex session" in i["fleet/b-working"]["subtitle"], "need attention" in d["title"]')" == "('! blocked (no session)', 'abs/(restricted)', False, True, True)" ]]; then echo 0; else echo 1; fi)" "$(pj 'd')"

echo "== 2. adapter: failed, slow, hostile and unsupported reads (stub kit)"
STUB="$T/stubkit"; mkdir -p "$STUB/bin"
cat > "$STUB/bin/fleet-task.sh" <<'EOF'
#!/usr/bin/env bash
case "${STUB_MODE:-ok}:$1" in
    fail:list) echo "error: task ledger: /l/abs/secret-slug.task: record damaged $(printf '\033[31mX\007')" >&2; exit 2 ;;
    *:list)
        printf '# task\tissue\tphase\tdelivery\towner\thandle\n'
        printf 'fleet/slow\tLYS-1\tdispatched\tnot-required\to\tmock:slow\n'
        printf 'fleet/unsup\tLYS-2\tdispatched\tnot-required\to\tmock:unsup\n'
        printf 'fleet/evil\tLYS-3\tdispatched\tnot-required\tow\033]0;pwn\007ner\tmock:evil\n'
        printf 'fleet/bad\033[2Jname\tLYS-4\tdispatched\tnot-required\to\tmock:x\n'
        printf 'fleet/worse\tLYS-5\tinvented-phase\tnot-required\to\tmock:x\n'
        printf 'fleet/short\tLYS-6\tdispatched\tnot-required\to\n'
        printf 'fleet/hand\tLYS-7\tdispatched\tnew-delivery\to\tssh:\033[2Jbox\n'
        printf 'fleet/slow\tLYS-8\tdispatched\tnot-required\to\tmock:x\n'
        printf 'fleet/odd\tLYS-9\tph\033[2Jase\tnot-required\to\tmock:x\n' ;;
    *:show)
        [[ "$2" == fleet/evil ]] && { printf 'model=\033[31mevil\nharness=$(reboot)\nupdated=never\nclass=secret\n'; exit 0; }
        printf 'class=internal\ntier=T1\nharness=pi\nprovider=lmstudio\nmodel=m\ncreated=2026-01-01T00:00:00Z\nupdated=2026-01-01T00:00:00Z\npr=-\nretry=-\n' ;;
esac
EOF
cat > "$STUB/bin/fleet-ctl.sh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"
case "$2" in
    mock:slow)  sleep 30; echo working ;;
    mock:unsup) echo "unsupported: x state" >&2; exit 3 ;;
    mock:evil)  printf 'working\033[2J\n' ;;
    *) echo working ;;
esac
EOF
chmod +x "$STUB/bin/"*.sh
export STUB_LOG="$T/stub.log"
T0=$(date +%s); HQ_KIT_ROOT="$STUB" HQ_STATE_TIMEOUT=1 "$HQ" status --json > "$T/snap.json" 2>"$T/snap.err"; T1=$(date +%s)
check "a hung state query is cut off at the deadline (took $((T1 - T0))s)" "$(if [[ $((T1 - T0)) -le 8 ]]; then echo 0; else echo 1; fi)"
exp "timed-out read: unknown, with the reason"   't["fleet/slow"]["worker"], "timed out" in t["fleet/slow"]["worker_detail"]' "('unknown', True)"
exp "driver exit 3: unsupported, never faked"    't["fleet/unsup"]["worker"]' "unsupported"
exp "a state word with escape bytes: unknown"    't["fleet/evil"]["worker"]' "unknown"
exp "no ledger line is dropped: all nine are rows"  'sorted(t), "6 ledger line(s) had an unexpected shape" in s["ledger_error"] or s["ledger_error"]' "(['?line-4', '?line-8', 'fleet/evil', 'fleet/hand', 'fleet/odd', 'fleet/short', 'fleet/slow', 'fleet/unsup', 'fleet/worse'], True)"
exp "an unexpected phase: phase unknown, rank 0, the word in the reason" 't["fleet/worse"]["phase"], t["fleet/worse"]["rank"], t["fleet/worse"]["attention"], t["fleet/worse"]["worker"]' "('unknown', 0, \"unexpected phase 'invented-phase'\", 'working')"
exp "a phase with escape bytes: unknown, the raw word is not repeated" 't["fleet/odd"]["phase"], t["fleet/odd"]["attention"]' "('unknown', \"unexpected phase '?'\")"
exp "a bad task name: phase error, rank 0, nothing asked about it" 't["?line-4"]["phase"], t["?line-4"]["rank"], t["?line-4"]["worker"], t["?line-4"]["attention"]' "('error', 0, 'unknown', 'task name not well-formed')"
exp "a short line: phase error, rank 0, its record still read" 't["fleet/short"]["phase"], t["fleet/short"]["rank"], t["fleet/short"]["class"], "5 field(s)" in t["fleet/short"]["attention"]' "('error', 0, 'internal', True)"
exp "a bad handle and delivery: kept, unknown, no state query" 't["fleet/hand"]["phase"], t["fleet/hand"]["delivery"], t["fleet/hand"]["handle"], t["fleet/hand"]["worker"], t["fleet/hand"]["rank"]' "('dispatched', 'unknown', '-', 'unknown', 0)"
exp "a task listed twice: the second is an error row" 't["?line-8"]["phase"], t["?line-8"]["attention"], t["fleet/slow"]["error"]' "('error', 'task listed twice', '')"
exp "hostile record values become ?"             't["fleet/evil"]["model"], t["fleet/evil"]["harness"], t["fleet/evil"]["class"], t["fleet/evil"]["updated"], t["fleet/evil"]["age_seconds"]' "('?', '?', '?', '?', None)"
check "no control byte anywhere in the snapshot or the table" "$(if python3 -c '
import json,sys,re
raw=open(sys.argv[1]).read(); s=json.loads(raw)
flat=json.dumps(s, ensure_ascii=False)
sys.exit(1 if re.search(r"[\x00-\x09\x0b-\x1f\x7f]", flat) or "\\u001b" in raw or "\\u0007" in raw else 0)' "$T/snap.json"; then echo 0; else echo 1; fi)"
TXT="$(COLUMNS=200 HQ_KIT_ROOT="$STUB" HQ_STATE_TIMEOUT=1 "$HQ" status 2>&1)"
check "the table has no escape bytes (NO_COLOR)" "$(if ! printf '%s' "$TXT" | LC_ALL=C grep -q "$(printf '[\001-\010\013-\037\177]')"; then echo 0; else echo 1; fi)"
check "the table shows them: phase unknown / error under NEEDS ATTENTION, with the reason" "$(if has "$TXT" "(unreadable line 4)" && has "$TXT" "unexpected phase 'invented-phase'" && has "$TXT" "fleet/worse" && has "$TXT" "NEEDS ATTENTION (8)" && has "$TXT" "shown under NEEDS ATTENTION"; then echo 0; else echo 1; fi)" "$TXT"
check "the table hides the slug of a task whose class could not be read" "$(if has "$TXT" "fleet/(class unread)" && ! has "$TXT" "fleet/evil"; then echo 0; else echo 1; fi)" "$TXT"
check "state is not asked for a bad handle or an unreadable line" "$(if [[ "$(grep -c . "$STUB_LOG")" == 10 ]] && ! grep -q 'ssh:' "$STUB_LOG"; then echo 0; else echo 1; fi)" "$(cat "$STUB_LOG")"
OUT="$(HQ_KIT_ROOT="$STUB" HQ_REX_BIN=/bin/true "$HQ" goto --json --no-app fleet/hand 2>&1)"; RC=$?
check "goto --json a task with a bad handle: one JSON line, ok false, exit 1" "$(if [[ $RC -eq 1 && "$OUT" == '{"hq": "goto", "ok": false'* ]] && has "$OUT" "Nothing was started"; then echo 0; else echo 1; fi)" "$OUT"
check "only \`state\` is ever asked of fleet-ctl.sh" "$(if ! grep -qv '^state ' "$STUB_LOG"; then echo 0; else echo 1; fi)" "$(cat "$STUB_LOG")"
STUB_MODE=fail HQ_KIT_ROOT="$STUB" "$HQ" status --json > "$T/snap.json" 2>/dev/null; RC=$?
exp "failed ledger read: ledger_ok false, sanitized reason, the damaged record's path (it names a task) hidden" 's["ledger_ok"], s["tasks"], "exit 2" in s["ledger_error"], "record damaged" in s["ledger_error"], "\x1b" in s["ledger_error"], "secret-slug" in s["ledger_error"]' "(False, [], True, True, False, False)"
check "failed ledger read: status exits 1" "$(if [[ $RC -eq 1 ]]; then echo 0; else echo 1; fi)"
TXT="$(STUB_MODE=fail HQ_KIT_ROOT="$STUB" "$HQ" monitor --once 2>&1)"; RC=$?
check "monitor --once says LEDGER READ FAILED and exits 1" "$(if has "$TXT" "LEDGER READ FAILED" && [[ $RC -eq 1 ]]; then echo 0; else echo 1; fi)" "$TXT"
OUT="$(python3 -B - "$KIT" <<'EOF'
import sys, time
sys.path.insert(0, sys.argv[1] + "/hq")
import hq_view
good = {"schema": 1, "read_at": int(time.time()) - 90, "took_seconds": 0.1, "ledger_ok": True, "ledger_error": "", "tasks": [
    {"task": "fleet/x", "client": "fleet", "slug": "x", "issue": "LYS-1", "phase": "dispatched", "worker": "working",
     "review": "-", "rank": 2, "attention": "working", "age_seconds": 5, "backend": "rex", "class": "internal",
     "harness": "claude", "model": "m", "handle": "rex:x", "marker": "none", "lock": "none", "retries": 0, "delivery": "not-required", "worker_detail": ""}]}
failed = {"schema": 1, "read_at": int(time.time()), "took_seconds": 0.1, "ledger_ok": False, "ledger_error": "ledger list failed (exit 2): boom", "tasks": []}
shown, last, since = hq_view.with_stale(good, None, None)
assert shown is good and since is None
shown, last, since = hq_view.with_stale(failed, last, since)
assert last is good and since == good["read_at"] and shown["tasks"][0]["stale"] is True
lines, keymap = hq_view.render(shown, 140, False, {}, since)
text = "\n".join(lines)
assert "STALE by" in text and "boom" in text and "STALE" in lines[-1], text
unknown = dict(good, tasks=[dict(good["tasks"][0], worker="unknown", rank=0, attention="worker state unknown", worker_detail="state query timed out after 5s")])
text = "\n".join(hq_view.render(unknown, 160, False, {"fleet/x": ("working", time.time() - 40)})[0])
assert "was working" in text and "timed out" in text, text
assert list(keymap) == ["1"], keymap
print("stale-ok")
EOF
)"
check "stale: a failed read shows the last good rows marked STALE with their age; unknown rows say what was last known" "$(if [[ "$OUT" == stale-ok ]]; then echo 0; else echo 1; fi)" "$OUT"

echo "== 3. monitor on a pty: draws, refreshes on r, quits on q, restores the terminal"
OUT="$(HQ_INTERVAL=5 python3 - "$HQ" <<'EOF'
import os, pty, select, sys, time, termios
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.argv[1], [sys.argv[1], "monitor"])
buf = b""
def pump(until, deadline):
    global buf
    end = time.time() + deadline
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                d = os.read(fd, 65536)
            except OSError:
                return False
            if not d:
                return False
            buf += d
            if until(buf):
                return True
    return False
os.write(fd, b"q")          # typed before the first frame is on screen: must be dropped, not obeyed
assert pump(lambda b: b.count(b"LYSTEN HQ") >= 1 and b"NEEDS ATTENTION" in b, 20), "no first frame"
time.sleep(0.5)
os.write(fd, b"r")
assert pump(lambda b: b.count(b"LYSTEN HQ") >= 2, 20), "r did not redraw"
time.sleep(0.5)             # the monitor drops keys typed before a frame is drawn; wait for it to listen
os.write(fd, b"q")
pump(lambda b: False, 2)
for _ in range(100):        # never wait forever on a monitor that did not quit
    done, status = os.waitpid(pid, os.WNOHANG)
    if done:
        break
    time.sleep(0.1)
else:
    os.kill(pid, 9); os.waitpid(pid, 0)
    raise SystemExit("q did not quit the monitor")
assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0, status
assert b"\x1b[?1049l" in buf and b"\x1b[?25h" in buf, "terminal not restored"
print("pty-ok")
EOF
)"
check "monitor pty session" "$(if [[ "$OUT" == pty-ok ]]; then echo 0; else echo 1; fi)" "$OUT"
AFTER2="$(tree_sum "$FLEET_TASK_DIR"; tree_sum "$FLEET_MOCK_DIR"; tree_sum "$FLEET_INBOX")"
check "the monitor changed nothing either" "$(if [[ "$BEFORE" == "$AFTER2" ]]; then echo 0; else echo 1; fi)"

echo "== 4. navigation refusals that need no Rex"
OUT="$(HQ_REX_BIN=/bin/true "$HQ" goto fleet/b-working 2>&1)"; RC=$?
check "goto a mock-backend task: exit 3, says nothing was started" "$(if [[ $RC -eq 3 ]] && has "$OUT" "Nothing was started"; then echo 0; else echo 1; fi)" "$OUT"
OUT="$(HQ_REX_BIN=/bin/true "$HQ" goto fleet/f-nohandle 2>&1)"; RC=$?
check "goto a task with no handle: exit 1" "$(if [[ $RC -eq 1 ]] && has "$OUT" "no handle"; then echo 0; else echo 1; fi)" "$OUT"
OUT="$(HQ_REX_BIN=/bin/true "$HQ" goto fleet/nope 2>&1)"; RC=$?
check "goto an unknown task: exit 1" "$(if [[ $RC -eq 1 ]] && has "$OUT" "not an open task"; then echo 0; else echo 1; fi)" "$OUT"
OUT="$("$HQ" goto 'fleet/../x' 2>&1)"; RC=$?; check "goto a malformed name: usage, exit 2" "$(if [[ $RC -eq 2 ]]; then echo 0; else echo 1; fi)" "$OUT"
OUT="$(HQ_REX_BIN=/bin/true "$HQ" goto --json --no-app fleet/b-working 2>/dev/null)"; RC=$?
check "goto --json on a mock-backend task: ok false in JSON, exit 3" "$(if [[ $RC -eq 3 && "$OUT" == '{"hq": "goto", "ok": false'* ]]; then echo 0; else echo 1; fi)" "$OUT"
OUT="$(HQ_REX_BIN=/bin/true "$HQ" goto --json --no-app abs/h-secret 2>&1)"
check "goto --json on a restricted task: the message uses the masked label, never the slug" "$(if has "$OUT" "abs/(restricted)" && ! has "$OUT" h-secret; then echo 0; else echo 1; fi)" "$OUT"
OUT="$(python3 -B - "$KIT" <<'EOF'
import sys
sys.path.insert(0, sys.argv[1] + "/hq")
import hq_view, hq_status, hq_rex
row = {"task": "fleet/b-working", "client": "fleet", "class": "internal", "handle": "rex:stale"}
real = hq_status.read_ledger_list
hq_status.read_ledger_list = lambda root: ([], {}, "", True)
gone = hq_view.go(row)
hq_status.read_ledger_list = real
called = []
hq_rex.goto_worker = lambda handle, task, app=True, label=None: called.append(handle) or {"label": label, "session_id": "s", "block_id": "b", "how": "x"}
hq_view.go(row)
assert gone.startswith("ERROR") and "not an open task" in gone, gone
assert called == ["mock:w.b"], called
print("fresh-ok")
EOF
)"
check "the monitor's key re-reads the ledger: a closed task is refused, a changed handle is the one used" "$(if [[ "$OUT" == fresh-ok ]]; then echo 0; else echo 1; fi)" "$OUT"
OUT="$(python3 -B - "$KIT" <<'EOF'
import os, sys
sys.path.insert(0, sys.argv[1] + "/hq")
import hq_status, hq_rex
RealRex = hq_rex.Rex
# 1. the display limit is not a lookup limit
line = lambda i: "fleet/t%03d\tLYS-%d\tdispatched\tnot-required\to\tmock:x" % (i, i)
hq_status._run = lambda argv, timeout, want_stderr=False, env=None: (0, "\n".join(line(i) for i in range(1, 202)), "")
rows, _, note, ok = hq_status.read_ledger_list("/kit")
assert ok and len(rows) == 201 and rows[-1]["task"] == "fleet/t201", len(rows)
# 2. a marker that cannot be looked at is not "none"
real = os.lstat
def deny(p, *a, **k):
    raise PermissionError(13, "denied", p)
os.lstat = deny
m = hq_status.read_markers(rows[:1], "/inbox")
os.lstat = real
assert m == {"fleet/t001": "unreadable"}, m
row = dict(rows[0], worker="working", marker="unreadable", review="-", lock="none")
assert hq_status.attention(row)[0] == 0, hq_status.attention(row)
assert hq_status.read_markers(rows[:1], "/nonexistent-inbox") == {"fleet/t001": "none"}
# 3. a handle with no @server means the default server, whatever the environment says
os.environ["HQ_REX_SERVER"] = "unix:///tmp/elsewhere.sock"
seen = []
class R(object):
    def __init__(self, server=None, binary=None): seen.append(server)
    def blocks(self, sid): return None
hq_rex.Rex = R
try:
    hq_rex.goto_worker("rex:%s/%s/1" % ("a" * 8 + "-aaaa-4aaa-8aaa-" + "a" * 12, "b" * 8 + "-bbbb-4bbb-8bbb-" + "b" * 12), "fleet/x")
except hq_rex.RexError:
    pass
assert seen == [""], seen
# 4. no line is wider than the pane, so nothing wraps and scrolls attention rows away
import hq_view, time
snap = {"read_at": int(time.time()), "took_seconds": 0.1, "ledger_ok": True, "ledger_error": "", "tasks": [
    {"task": "fleet/long-worker-task-name-%d" % i, "client": "fleet", "issue": "LYS-1", "phase": "dispatched", "worker": "blocked",
     "review": "-", "rank": 0, "attention": "worker is blocked", "age_seconds": 5, "backend": "rex", "class": "internal",
     "harness": "claude", "model": "m", "marker": "none", "lock": "none", "retries": 0, "delivery": "not-required", "worker_detail": ""}
    for i in range(12)]}
for w in (1, 9, 20, 32, 40, 52, 64, 80, 100, 160):
    lines, keymap = hq_view.render(snap, w, max_rows=3 if w < 20 else None, message="x" * 300)
    assert max(len(x) for x in lines) <= w, (w, max(len(x) for x in lines))
    assert len(keymap) == (12 if w >= 20 else 3), (w, len(keymap))
# 4a. ...nor taller: every row with a key is on screen, in panes of any height
for h in (4, 6, 8, 12, 24):
    lines, keymap = hq_view.fit(snap, 80, h, False, {}, None, "")
    assert len(lines) + 2 <= max(h, 3), (h, len(lines))
    shown = "\n".join(lines)
    assert all(r["task"] in shown for r in keymap.values()), (h, sorted(keymap))
# 4a2. an escape sequence is swallowed whole, never read as row keys
r_fd, w_fd = os.pipe()
rk = hq_view.RawKeys(); rk.fd = r_fd
os.write(w_fd, b"\x1b[5~")
assert rk.read(1) == "" and rk.read(0.2) == "", "escape bytes leaked"
os.write(w_fd, b"5")
assert rk.read(1) == "5"
import threading
os.write(w_fd, b"\x1b[")                                  # ...also when it arrives in pieces
threading.Timer(0.3, lambda: os.write(w_fd, b"5~7")).start()
assert rk.read(1) == "" and rk.read(1) == "7", "a late escape suffix was read as a key"
os.write(w_fd, b"\x1b")                                   # ...and when the gap is right after ESC
threading.Timer(0.3, lambda: os.write(w_fd, b"[5~8")).start()
assert rk.read(1) == "" and rk.read(1) == "8", "a late escape introducer was read as keys"
os.write(w_fd, b"3\x1b[")                                 # ...and when the drain at a redraw cuts it in two
threading.Timer(0.3, lambda: os.write(w_fd, b"5~9")).start()
rk.drain()
assert rk.read(1) == "9", "the tail of an escape sequence cut by the drain was read as a key"
os.write(w_fd, b"46\x1b[5~")                              # whole keys and whole sequences are just dropped
rk.drain()
assert rk.read(0.2) == "", "a key typed before the frame survived the drain"
# 4b. a block list without placement, or a placed block without a window, is not an inventory
class P(RealRex):
    def __init__(self): self.bin, self.server = "/bin/true", ""
    def run(self, args, client=None): return 0, self.out, ""
for bad in ('{"blocks": [{"block_id": "block:%s", "label": "hq-monitor"}]}', '{"blocks": [{"block_id": "block:%s", "placement": "placed"}]}'):
    r = P(); r.out = bad % ("b" * 8 + "-bbbb-4bbb-8bbb-" + "b" * 12)
    try:
        r.blocks("session:x"); raise SystemExit("accepted " + bad)
    except hq_rex.RexError:
        pass
# 4c. a PR reference as long as the ledger allows is a PR; an unreadable one is `?`, not "no PR"
long_pr = "https://gitlab.example.com/" + "g/" * 170 + "-/merge_requests/1"
hq_status._run = lambda argv, timeout, want_stderr=False, env=None: (0, "class=internal\n", "")
assert hq_status.read_ledger_show("/kit", "fleet/x")[0]["pr"] == "?", "a record with no pr line read as no PR"
for pr, want, err in ((long_pr, long_pr, None), ("-", "-", None), ("javascript:x", "?", "pr reference unreadable")):
    hq_status._run = lambda argv, timeout, want_stderr=False, env=None, pr=pr: (0, "class=internal\npr=%s\n" % pr, "")
    f, e = hq_status.read_ledger_show("/kit", "fleet/x")
    assert (f["pr"], e) == (want, err), (f["pr"], e)
assert hq_status.review_readiness("in-review", "working", "none", "?") == "unknown"
assert hq_status.review_readiness("in-review", "working", "none", "-") == "no-pr"
# 5. markers are judged over every row, also those past the display limit
hq_status._run = lambda argv, timeout, want_stderr=False, env=None: (
    (0, "\n".join(["a/b--c\tLYS-1\tdispatched\tnot-required\to\tmock:x"] + [line(i) for i in range(1, 200)]
                  + ["a--b/c\tLYS-2\tdispatched\tnot-required\to\tmock:x"]), "") if argv[-1] == "list" else (1, "", ""))
os.lstat = lambda p, *a, **k: real("/bin/sh") if p.endswith("a--b--c.finished") else real(p, *a, **k)
snap = hq_status.snapshot("/kit")
os.lstat = real
t = {x["task"]: x for x in snap["tasks"]}
assert len(t) == 200 and "a--b/c" not in t and t["a/b--c"]["marker"] == "ambiguous" and t["a/b--c"]["rank"] == 0, t["a/b--c"]
assert "first 200 of 201" in snap["ledger_error"]
print("pass3-ok")
EOF
)"
check "display limit is not a lookup limit; unreadable inbox is not 'no marker'; unsuffixed handle = default server; no line wider than the pane; markers judged past the display limit" "$(if [[ "$OUT" == pass3-ok ]]; then echo 0; else echo 1; fi)" "$OUT"
OUT="$("$HQ" goto --json '?line-4' 2>/dev/null)"; RC=$?
check "goto --json an unreadable-line id: ok false, exit 2" "$(if [[ $RC -eq 2 && "$OUT" == '{"hq": "goto", "ok": false'* ]]; then echo 0; else echo 1; fi)" "$OUT"
OUT="$(HQ_REX_BIN="$KIT/bin/hq.sh" HQ_REX_SERVER=unix://"$T"/none.sock "$HQ" home 2>&1)"; RC=$?
check "a rex binary that is not Rex is reported, exit 1" "$(if [[ $RC -eq 1 ]]; then echo 0; else echo 1; fi)" "$OUT"
CALLS="$(grep -ohE '"fleet-(task|ctl)\.sh"\), "[a-z-]+"' "$KIT"/hq/*.py | sed -E 's/.*, "([a-z-]+)"/\1/' | sort -u | tr '\n' ' ')"
check "hq sources run only: fleet-task.sh list, show; fleet-ctl.sh state" "$(if [[ "$CALLS" == "list show state " && "$(grep -cE 'fleet-(task|ctl)\.sh"' "$KIT"/hq/hq_status.py)" == 3 ]]; then echo 0; else echo 1; fi)" "$CALLS"

echo "== 5. Rex: private server (layout, focus, return to HQ)"
REAL="${HQ_TEST_REX_BIN:-}"
if [[ -z "$REAL" ]]; then
    # the kit's own rule (rex on PATH, else the CLI a Rex app installed), so the Rex part
    # runs wherever HQ itself would find a CLI
    REAL="$(python3 -B -c 'import sys; sys.path.insert(0, sys.argv[1]); import hq_rex; print(hq_rex.resolve_bin())' "$KIT/hq" 2>/dev/null || true)"
fi
SOCK="$T/rex/s.sock"; ADDR="unix://$SOCK"
if [[ -n "$REAL" && -x "$REAL" ]]; then
    # The private server's OWN config loads hq/init.lua, so the actions are also run the
    # way the app runs them (by the server, from its config). Its environment names
    # this server, so an action's bin/hq.sh can never reach the machine's real one.
    mkdir -p "$T/rex" && chmod 700 "$T/rex" && printf 'dofile("%s/hq/init.lua")\n' "$KIT" > "$T/rex/init.lua"
    HQ_REX_BIN="$REAL" HQ_REX_SERVER="$ADDR" HQ_REX_CLIENT=none "$REAL" server run --listen "$ADDR" --state-dir "$T/rex/state" --restore=false --config "$T/rex/init.lua" >"$T/rex/server.log" 2>&1 &
    SERVER_PID=$!
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        "$REAL" --autostart=false -S "$ADDR" whoami --json 2>/dev/null | grep -q api_revision && break
        sleep 0.5
    done
fi
if [[ -z "$SERVER_PID" ]] || ! "$REAL" --autostart=false -S "$ADDR" whoami --json 2>/dev/null | grep -q api_revision; then
    skip "no usable rex CLI (set HQ_TEST_REX_BIN) — the Rex part did not run"
else
    rx() { "$REAL" --autostart=false -S "$ADDR" "$@"; }
    jq1() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }
    nsess() { rx ls --json | jq1 'len(d["sessions"])'; }
    labels() { rx block ls -s "$1" --json | jq1 'sorted((b["label"], b["block_id"]) for b in d["blocks"])'; }
    echo "      server: $(rx whoami --json | jq1 '"build %s, API revision %s" % (d["rex_version"], d["api_revision"])')"
    # The fake CLI: everything goes to the real one, except a client action
    # (there is no Rex app on the private server), which is logged instead.
    FAKE="$T/fake-rex"; export SELECT_LOG="$T/select.log"; : > "$SELECT_LOG"
    cat > "$FAKE" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do [[ "\$a" == session.select ]] && { echo "\$*" >> "$SELECT_LOG"; exit 0; }; done
exec "$REAL" "\$@"
EOF
    chmod +x "$FAKE"
    export HQ_REX_BIN="$FAKE" HQ_REX_SERVER="$ADDR" HQ_INTERVAL=5
    # FLEET_REX_BIN stays UNSET on purpose: drivers/rex.sh must get the Rex CLI from HQ's
    # own state queries (hq_status.driver_env), as on a Mac with no `rex` on PATH.

    OUT="$("$HQ" home 2>&1)"; RC=$?; check "home with no HQ open: error, exit 1" "$(if [[ $RC -eq 1 ]] && has "$OUT" "not open"; then echo 0; else echo 1; fi)" "$OUT"
    check "home with no HQ open created nothing" "$(if [[ "$(rx ls --json | jq1 'len(d["sessions"])')" == 0 ]]; then echo 0; else echo 1; fi)"
    # home --open (what the Return to HQ action runs): opens HQ when it is not open, once.
    OUT="$("$HQ" home --open --no-app --json 2>&1)"; RC=$?
    NSID="$(printf '%s' "$OUT" | jq1 'd["session_id"]' 2>/dev/null)"
    check "home --open with no HQ open: opens it (one session, three panes) and returns it" "$(if [[ $RC -eq 0 && "$(printf '%s' "$OUT" | jq1 'd["ok"], d["opened"]')" == "(True, True)" && "$(rx ls --json | jq1 'len(d["sessions"])')" == 1 && "$(rx block ls -s "$NSID" --json | jq1 'len(d["blocks"])')" == 3 ]]; then echo 0; else echo 1; fi)" "$OUT"
    OUT="$("$HQ" home --open --no-app --json 2>&1)"; RC=$?
    check "home --open with HQ open: the same session, nothing created" "$(if [[ $RC -eq 0 && "$(printf '%s' "$OUT" | jq1 'd["session_id"], d["opened"]')" == "('$NSID', False)" && "$(rx ls --json | jq1 'len(d["sessions"])')" == 1 && "$(rx block ls -s "$NSID" --json | jq1 'len(d["blocks"])')" == 3 ]]; then echo 0; else echo 1; fi)" "$OUT"
    rx kill "$NSID" >/dev/null 2>&1

    # --adopt: an existing "orchestrator" session is extended, never duplicated.
    ORCH="$(rx new my-orchestrator -c "$T" --json -- sh -c 'echo ORCH-RUNNING; exec sleep 600')"
    OSID="$(printf '%s' "$ORCH" | jq1 'd["session_id"]')"; OBID="$(printf '%s' "$ORCH" | jq1 'd["initial_windows"][0]["block_ids"][0]')"
    OLABEL="$(rx block ls -s "$OSID" --json | jq1 'd["blocks"][0]["label"]')"
    OUT="$(REX_SESSION="$OSID" REX_BLOCK="$OBID" "$HQ" open --adopt 2>&1)"; check "open --adopt: exit 0" $? "$OUT"
    L1="$(labels "$OSID")"
    OUT="$(REX_SESSION="$OSID" REX_BLOCK="$OBID" "$HQ" open --adopt 2>&1)"; check "open --adopt again: exit 0" $? "$OUT"
    "$HQ" open >/dev/null 2>&1
    L2="$(labels "$OSID")"
    check "adopt: reopening (with and without --adopt) reuses the same panes" "$(if [[ "$L1" == "$L2" ]]; then echo 0; else echo 1; fi)" "$L1 / $L2"
    check "adopt: one session, three panes, orchestrator pane label untouched" "$(if [[ "$(nsess)" == 1 && "$(rx block ls -s "$OSID" --json | jq1 'len(d["blocks"])')" == 3 ]] && has "$L2" "'$OLABEL', '$OBID'"; then echo 0; else echo 1; fi)" "$L2"
    check "adopt: the orchestrator's program was not restarted or typed into" "$(if C="$(rx capture -s "$OSID" -b "$OBID" --trim)"; [[ "$C" == "ORCH-RUNNING" ]]; then echo 0; else echo 1; fi)"
    check "adopt: focus stayed on the orchestrator pane" "$(if [[ "$(rx session inspect "$OSID" --json | jq1 'd["windows"][0]["focused_block_id"]')" == "$OBID" ]]; then echo 0; else echo 1; fi)"
    rx session rename "$OSID" lysten-hq >/dev/null 2>&1
    "$HQ" open >/dev/null 2>&1
    check "adopt: an adopted session that is NAMED lysten-hq still gets no orchestrator pane of HQ's" "$(if [[ "$(rx ls --json | jq1 'd["sessions"][0]["label"]')" == lysten-hq && "$(rx block ls -s "$OSID" --json | jq1 'len(d["blocks"])')" == 3 ]]; then echo 0; else echo 1; fi)" "$(labels "$OSID")"
    rx session rename "$OSID" my-orchestrator >/dev/null 2>&1
    check "adopt: session label untouched" "$(if [[ "$(rx ls --json | jq1 'd["sessions"][0]["label"]')" == my-orchestrator ]]; then echo 0; else echo 1; fi)"
    # A real Rex pane has REX_BLOCK and (on the installed build) no REX_SESSION: adopt finds
    # the session that holds the pane.
    OUT="$(env -u REX_SESSION REX_BLOCK="$OBID" "$HQ" open --adopt 2>&1)"; RC=$?
    check "adopt with REX_BLOCK only: finds the pane's session, creates nothing" "$(if [[ $RC -eq 0 ]] && has "$OUT" "$OSID" && [[ "$(nsess)" == 1 && "$(rx block ls -s "$OSID" --json | jq1 'len(d["blocks"])')" == 3 ]]; then echo 0; else echo 1; fi)" "$OUT"
    export HQ_REX_CLIENT=fake-app
    OUT="$("$HQ" home 2>&1)"; RC=$?; check "home: asks the app for exactly the HQ session" "$(if [[ $RC -eq 0 ]] && grep -q -- "-C fake-app do session.select session_id=$OSID window_id=window:" "$SELECT_LOG"; then echo 0; else echo 1; fi)" "$OUT $(cat "$SELECT_LOG")"
    LUA="$(rx "do" "$KIT/hq/init.lua" --action lysten_hq_home --json 2>&1)"
    check "init.lua lysten_hq_home (as a script) finds the same session (no app here: shown false)" "$(if [[ "$(printf '%s' "$LUA" | jq1 'd["session_id"], d["shown"]' 2>&1)" == "('$OSID', False)" ]]; then echo 0; else echo 1; fi)" "$LUA"
    # Run by the server, the session switch IS queued for "the client that ran the action";
    # the CLI has none, and says so on stderr — which shows the hand-off was attempted.
    LUA="$(rx "do" lysten_hq_home --json 2>"$T/lua.err")"
    check "lysten_hq_home run by the server from its config: the same session, session.select queued" "$(if [[ "$(printf '%s' "$LUA" | jq1 'd["session_id"], d["shown"]' 2>&1)" == "('$OSID', True)" ]] && grep -q 'client action was not delivered' "$T/lua.err"; then echo 0; else echo 1; fi)" "$LUA $(cat "$T/lua.err")"
    rx kill "$OSID" >/dev/null 2>&1

    # A fresh HQ session.
    OUT="$("$HQ" open 2>&1)"; check "open: exit 0" $? "$OUT"
    HSID="$(rx ls --json | jq1 'd["sessions"][0]["session_id"]')"
    L1="$(labels "$HSID")"
    OUT="$("$HQ" open 2>&1)"; check "open again: exit 0" $? "$OUT"
    L2="$(labels "$HSID")"
    check "open twice: one session, the same three labelled panes" "$(if [[ "$(nsess)" == 1 && "$L1" == "$L2" ]] && has "$L1" hq-orchestrator && has "$L1" hq-monitor && has "$L1" hq-shell; then echo 0; else echo 1; fi)" "$L1"
    rx kill "$HSID" >/dev/null 2>&1
    # Simultaneous open: four at the same instant must still make ONE HQ.
    for i in 1 2 3 4; do "$HQ" open > "$T/open.$i.out" 2>&1 & eval "OP$i=\$!"; done
    ORC=0; for i in 1 2 3 4; do eval "wait \$OP$i" || ORC=1; done
    HSID="$(rx ls --json | jq1 'd["sessions"][0]["session_id"]')"
    check "four simultaneous opens: all exit 0, one session, exactly three panes, one of each label" "$(if [[ $ORC -eq 0 && "$(nsess)" == 1 && "$(rx block ls -s "$HSID" --json | jq1 'sorted(b["label"] for b in d["blocks"])')" == "['hq-monitor', 'hq-orchestrator', 'hq-shell']" && "$(cat "$T"/open.?.out | grep -c '^created HQ session')" == 1 ]]; then echo 0; else echo 1; fi)" "$(cat "$T"/open.?.out; labels "$HSID")"
    HORCH="$(rx block ls -s "$HSID" --json | jq1 '[b["block_id"] for b in d["blocks"] if b["label"]=="hq-orchestrator"][0]')"
    # A create that fails half-way (here: the first pane cannot be labelled; a lost answer is
    # the same state) leaves ONE session, which the next open finds and completes. Nothing is killed.
    NORENAME="$T/norename-rex"
    cat > "$NORENAME" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do [[ "\$a" == rename ]] && { echo "rename refused (test)" >&2; exit 1; }; done
exec "$REAL" "\$@"
EOF
    chmod +x "$NORENAME"; rx kill "$HSID" >/dev/null 2>&1
    BYSTANDER="$(rx new lysten-hq -c "$T" --json -- sleep 600 | jq1 'd["session_id"]')"     # same name, not HQ's
    OUT="$(HQ_REX_BIN="$NORENAME" "$HQ" open 2>&1)"; RC=$?
    check "open whose first label fails: exit 1, says to run open again, removes nothing" "$(if [[ $RC -eq 1 && "$(nsess)" == 2 ]] && has "$OUT" "Run bin/hq.sh open again"; then echo 0; else echo 1; fi)" "$OUT"
    OUT="$(HQ_REX_BIN="$NORENAME" "$HQ" open 2>&1)"; RC=$?
    check "open again while it still fails: no second half-made session" "$(if [[ $RC -eq 1 && "$(nsess)" == 2 ]]; then echo 0; else echo 1; fi)" "$OUT"
    NOWIN="$T/nowin-rex"
    cat > "$NOWIN" <<EOF
#!/usr/bin/env bash
[[ "\$*" == *" window ls "* ]] && { echo "window ls timed out (test)" >&2; exit 124; }
exec "$REAL" "\$@"
EOF
    chmod +x "$NOWIN"
    OUT="$(HQ_REX_BIN="$NOWIN" "$HQ" open 2>&1)"; RC=$?
    check "open that cannot read the window labels stops: it does not take 'unreadable' for 'no HQ' and create another" "$(if [[ $RC -ne 0 && "$(nsess)" == 2 ]] && has "$OUT" "list windows"; then echo 0; else echo 1; fi)" "$OUT"
    for shape in '{}' '{"sessions": [{"label": "x"}]}'; do
        BADLS="$T/badls-rex"
        cat > "$BADLS" <<EOF
#!/usr/bin/env bash
[[ "\$*" == *" ls --json" ]] && { printf '%s\n' '$shape'; exit 0; }
exec "$REAL" "\$@"
EOF
        chmod +x "$BADLS"
        OUT="$(HQ_REX_BIN="$BADLS" "$HQ" open 2>&1)"; RC=$?
        check "open on a session list that is not an inventory ($shape) stops and creates nothing" "$(if [[ $RC -ne 0 && "$(nsess)" == 2 ]] && has "$OUT" "unexpected JSON"; then echo 0; else echo 1; fi)" "$OUT"
    done
    OUT="$("$HQ" open 2>&1)"; RC=$?
    check "the next open completes the half-made session: still two sessions, the bystander named lysten-hq untouched" "$(if [[ $RC -eq 0 && "$(nsess)" == 2 ]] && has "$OUT" "completing a half-made HQ session" && [[ "$(rx block ls -s "$BYSTANDER" --json | jq1 'len(d["blocks"])')" == 1 ]]; then echo 0; else echo 1; fi)" "$OUT"
    rx kill "$BYSTANDER" >/dev/null 2>&1
    OUT="$(TMPDIR="$T/other-tmp" "$HQ" open 2>&1)"; RC=$?
    check "the open lock does not depend on TMPDIR or the server's spelling (one file per account)" "$(if [[ $RC -eq 0 && "$(python3 -B -c 'import os,sys; sys.path.insert(0, sys.argv[1]); import hq_rex; a=hq_rex.OpenLock().path; os.environ["TMPDIR"]="/nonexistent"; os.environ["HOME"]="/nonexistent"; print(a == hq_rex.OpenLock().path and a.endswith("/.local/state/lysten-hq/open.lock"))' "$KIT/hq")" == True ]]; then echo 0; else echo 1; fi)" "$OUT"
    "$HQ" open >/dev/null 2>&1
    HSID="$(rx ls --json | jq1 'd["sessions"][0]["session_id"]')"
    HORCH="$(rx block ls -s "$HSID" --json | jq1 '[b["block_id"] for b in d["blocks"] if b["label"]=="hq-orchestrator"][0]')"
    HMON="$(rx block ls -s "$HSID" --json | jq1 '[b["block_id"] for b in d["blocks"] if b["label"]=="hq-monitor"][0]')"
    check "open: the orchestrator pane is a plain shell — no agent was launched" "$(if P="$(rx block call -s "$HSID" -b "$HORCH" process 2>&1)"; ! has "$P" claude && ! has "$P" pi-orchestrator && ! has "$P" codex; then echo 0; else echo 1; fi)"
    check "open: focus stayed on the first pane" "$(if [[ "$(rx session inspect "$HSID" --json | jq1 'd["windows"][0]["focused_block_id"]')" == "$HORCH" ]]; then echo 0; else echo 1; fi)"
    SEEN=1; for _ in 1 2 3 4 5 6 7 8 9 10; do C="$(rx capture -s "$HSID" -b "$HMON" --trim 2>/dev/null)"; has "$C" "LYSTEN HQ" && has "$C" "fleet/a-blocked" && { SEEN=0; break; }; sleep 1; done
    check "the monitor pane shows the synthetic fleet" $SEEN "$C"
    rx block close -s "$HSID" "$HMON" >/dev/null 2>&1
    OUT="$("$HQ" open 2>&1)"
    L3="$(labels "$HSID")"
    check "monitor pane closed, then open: only the monitor is recreated" "$(if has "$OUT" "created monitor pane" && has "$OUT" "shell pane exists" && has "$L3" "$HORCH" && [[ "$(nsess)" == 1 && "$(rx block ls -s "$HSID" --json | jq1 'len(d["blocks"])')" == 3 ]]; then echo 0; else echo 1; fi)" "$OUT"

    HMON2="$(rx block ls -s "$HSID" --json | jq1 '[b["block_id"] for b in d["blocks"] if b["label"]=="hq-monitor"][0]')"
    rx block close -s "$HSID" "$(rx block ls -s "$HSID" --json | jq1 '[b["block_id"] for b in d["blocks"] if b["label"]=="hq-monitor"][0]')" >/dev/null 2>&1
    OUT="$("$HQ" home --monitor --no-app 2>&1)"; RC=$?
    check "the terminal picker with no monitor pane: an error that says so, not a silent success" "$(if [[ $RC -eq 1 ]] && has "$OUT" "monitor pane is not"; then echo 0; else echo 1; fi)" "$OUT"
    "$HQ" open >/dev/null 2>&1
    rx block close -s "$HSID" "$HORCH" >/dev/null 2>&1
    OUT="$("$HQ" open 2>&1)"; RC=$?
    check "standalone HQ with its left pane closed: open puts a plain shell back, three panes, one of each label" "$(if [[ $RC -eq 0 && "$(rx block ls -s "$HSID" --json | jq1 'sorted(b["label"] for b in d["blocks"])')" == "['hq-monitor', 'hq-orchestrator', 'hq-shell']" ]] && has "$OUT" "created orchestrator shell pane"; then echo 0; else echo 1; fi)" "$OUT"
    HORCH="$(rx block ls -s "$HSID" --json | jq1 '[b["block_id"] for b in d["blocks"] if b["label"]=="hq-orchestrator"][0]')"
    HMON2="$(rx block ls -s "$HSID" --json | jq1 '[b["block_id"] for b in d["blocks"] if b["label"]=="hq-monitor"][0]')"
    # Two synthetic "workers": plain sessions with two panes each, no agent.
    mkworker() {   # NAME ISSUE -> sets WSID WBID WWIN WPID
        local c; c="$(rx new "fleet/$1" -c "$T" --json -- sleep 600)"
        WSID="$(printf '%s' "$c" | jq1 'd["session_id"]')"; WBID="$(printf '%s' "$c" | jq1 'd["initial_windows"][0]["block_ids"][0]')"
        WWIN="$(printf '%s' "$c" | jq1 'd["initial_windows"][0]["window_id"]')"
        rx split -s "$WSID" -b "$WBID" --json -- sleep 600 >/dev/null     # takes focus away from the worker's block
        WPID="$(rx block call -s "$WSID" -b "$WBID" process 2>/dev/null | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin); print(int((d.get("child") or {}).get("pid") or 0))
except Exception: print(0)')"
        claim fleet "$1" "$2" internal "rex:${WSID#session:}/${WBID#block:}/${WPID}@$ADDR"
    }
    HQ_FOCUS0="$(rx session inspect "$HSID" --json | jq1 'd["active_window_id"], d["windows"][0]["focused_block_id"]')"
    mkworker w-one LYS-9101; S1="$WSID"; B1="$WBID"; W1="$WWIN"
    mkworker w-two LYS-9102; S2="$WSID"; B2="$WBID"; W2="$WWIN"
    check "background \`rex new\` (how drivers/rex.sh launches) left the HQ session's active window and focus alone (server side)" "$(if [[ "$(rx session inspect "$HSID" --json | jq1 'd["active_window_id"], d["windows"][0]["focused_block_id"]')" == "$HQ_FOCUS0" ]]; then echo 0; else echo 1; fi)"
    N0="$(nsess)"; LB="$(tree_sum "$FLEET_TASK_DIR")"; : > "$SELECT_LOG"
    snap
    exp "rex handles read through fleet-ctl.sh and drivers/rex.sh with HQ's own FLEET_REX_BIN: a backend state, not unknown" 't["fleet/w-one"]["worker"], t["fleet/w-one"]["backend"]' "('working', 'rex')"
    OUT="$("$HQ" goto fleet/w-one 2>&1)"; check "goto worker one: exit 0" $? "$OUT"
    check "goto one: the app is asked for exactly that session and window" "$(if grep -qx -- ".* -C fake-app do session.select session_id=$S1 window_id=$W1" "$SELECT_LOG"; then echo 0; else echo 1; fi)" "$(cat "$SELECT_LOG")"
    check "goto one: the worker's own block has focus in its session" "$(if [[ "$(rx session inspect "$S1" --json | jq1 'd["windows"][0]["focused_block_id"]')" == "$B1" ]]; then echo 0; else echo 1; fi)"
    OUT="$(printf 'q\n' | "$HQ" pick 2>&1)"; RC=$?; check "pick, q: nothing chosen, exit 1" "$(if [[ $RC -eq 1 ]] && has "$OUT" "nothing chosen"; then echo 0; else echo 1; fi)" "$OUT"
    KEY="$(COLUMNS=200 "$HQ" pick </dev/null 2>/dev/null | awk '$2=="fleet/w-two"{print $1}')"
    OUT="$(printf '%s\n' "$KEY" | "$HQ" pick 2>&1)"; check "pick worker two by its key ($KEY): exit 0" $? "$OUT"
    check "pick two: exactly that session and window, block focused" "$(if tail -1 "$SELECT_LOG" | grep -q -- "session_id=$S2 window_id=$W2\$" && [[ "$(rx session inspect "$S2" --json | jq1 'd["windows"][0]["focused_block_id"]')" == "$B2" ]]; then echo 0; else echo 1; fi)" "$(cat "$SELECT_LOG")"
    # The native action. `rex do FILE --action` is a script, where rex.ui.pick answers
    # "unsupported" and there is no app: this proves the action's wiring and its
    # fallback, not the palette (that needs the config line and the Rex app).
    NSEL="$(grep -c 'session.select' "$SELECT_LOG")"
    rx focus -s "$S1" "$(rx block ls -s "$S1" --json | jq1 '[b["block_id"] for b in d["blocks"] if b["block_id"] != "'"$B1"'"][0]')" >/dev/null 2>&1
    LUA="$(rx "do" "$KIT/hq/init.lua" --action lysten_hq_pick task=fleet/w-one --json 2>&1)"
    check "init.lua lysten_hq_pick task=…: native path, exact session / block / window, block focused (no app here: shown false)" "$(if [[ "$(printf '%s' "$LUA" | jq1 'd["picker"], d["session_id"], d["block_id"], d["window_id"], d["shown"]' 2>&1)" == "('native', '$S1', '$B1', '$W1', False)" && "$(rx session inspect "$S1" --json | jq1 'd["windows"][0]["focused_block_id"]')" == "$B1" ]]; then echo 0; else echo 1; fi)" "$LUA"
    LUA="$(rx "do" "$KIT/hq/init.lua" --action lysten_hq_pick --json 2>&1)"
    check "init.lua lysten_hq_pick with no palette: falls back to the terminal picker — HQ session, monitor pane focused" "$(if [[ "$(printf '%s' "$LUA" | jq1 'd["picker"], d["fallback"], d["session_id"], d["monitor_id"]' 2>&1)" == "('terminal', 'unsupported', '$HSID', '$HMON2')" && "$(rx session inspect "$HSID" --json | jq1 'd["windows"][0]["focused_block_id"]')" == "$HMON2" ]]; then echo 0; else echo 1; fi)" "$LUA"
    rx focus -s "$HSID" "$HORCH" >/dev/null 2>&1
    LUA="$(rx "do" lysten_hq_pick --json 2>/dev/null)"
    check "lysten_hq_pick run by the server from its config: rex.ui.pick is asked, no app answers (no_client), terminal fallback" "$(if [[ "$(printf '%s' "$LUA" | jq1 'd["picker"], d["fallback"], d["session_id"], d["monitor_id"]' 2>&1)" == "('terminal', 'no_client', '$HSID', '$HMON2')" && "$(rx session inspect "$HSID" --json | jq1 'd["windows"][0]["focused_block_id"]')" == "$HMON2" ]]; then echo 0; else echo 1; fi)" "$LUA"
    rx focus -s "$S2" "$(rx block ls -s "$S2" --json | jq1 '[b["block_id"] for b in d["blocks"] if b["block_id"] != "'"$B2"'"][0]')" >/dev/null 2>&1
    LUA="$(rx "do" lysten_hq_pick task=fleet/w-two --json 2>/dev/null)"
    check "lysten_hq_pick task=… run by the server: exact session / block / window, block focused" "$(if [[ "$(printf '%s' "$LUA" | jq1 'd["picker"], d["session_id"], d["block_id"], d["window_id"]' 2>&1)" == "('native', '$S2', '$B2', '$W2')" && "$(rx session inspect "$S2" --json | jq1 'd["windows"][0]["focused_block_id"]')" == "$B2" ]]; then echo 0; else echo 1; fi)" "$LUA"
    LUA="$(rx "do" "$KIT/hq/init.lua" --action lysten_hq_pick task=fleet/b-working --json 2>&1)"; RC=$?
    check "init.lua lysten_hq_pick on a task with no Rex session: the action fails with the reason" "$(if [[ $RC -ne 0 ]] && has "$LUA" "Nothing was started"; then echo 0; else echo 1; fi)" "$LUA"
    # The palette loop itself, with the app's answers scripted: rex.ui.pick is replaced by a
    # stub that first chooses a row with no Rex session, then worker one; the adapter's
    # warning is injected into the pick answer. Everything else (bin/hq.sh, the server) is real.
    cat > "$T/pickloop.lua" <<LUAEOF
local acts, titles, n = {}, {}, 0
local seq = { "fleet/b-working", "fleet/w-one" }
local real_exec = rex.exec
rex.action = function(t) acts[t.name] = t end
rex.exec = function(argv, o)
  local r, e = real_exec(argv, o)
  if r and argv[#argv - 1] == "pick" then
    return { code = r.code, stdout = (r.stdout:gsub('"note": ""', '"note": "first 200 of 201 shown"')) }
  end
  return r, e
end
rex.ui = { pick = function(o) n = n + 1; titles[n] = o.title; return seq[n] end }
dofile("$KIT/hq/init.lua")
local res = acts.lysten_hq_pick.run({}, {})
return { asked = n, second = titles[2], task = res and res.task, block_id = res and res.block_id }
LUAEOF
    LUA="$(rx "do" "$T/pickloop.lua" --json 2>&1)"
    check "palette loop: a row with no Rex session asks again (naming it, keeping the adapter's warning), then goes to the worker chosen next" "$(if [[ "$(printf '%s' "$LUA" | jq1 'd["asked"], d["second"], d["task"], d["block_id"]' 2>&1)" == "(2, 'fleet/b-working has no Rex session to go to. Pick another, or Esc [first 200 of 201 shown]', 'fleet/w-one', '$B1')" ]]; then echo 0; else echo 1; fi)" "$LUA"
    cat > "$T/pickempty.lua" <<LUAEOF
local acts, n, title, ids = {}, 0, nil, nil
local real_exec = rex.exec
rex.action = function(t) acts[t.name] = t end
rex.exec = function(argv, o)
  if argv[#argv - 1] == "pick" then
    return { code = 0, stdout = '{"hq": "pick", "ok": true, "error": "", "note": "", "title": "x", "items": []}' }
  end
  return real_exec(argv, o)
end
rex.ui = { pick = function(o) n = n + 1; title = o.title; ids = #o.items; return "none" end }
dofile("$KIT/hq/init.lua")
local ok, res = pcall(acts.lysten_hq_pick.run, {}, {})
return { ok = ok, asked = n, title = title, rows = ids, tasks = type(res) == "table" and res.tasks, task = type(res) == "table" and res.task }
LUAEOF
    LUA="$(rx "do" "$T/pickempty.lua" --json 2>&1)"
    check "palette with an empty ledger: one notice row, no error, choosing it goes nowhere" "$(if [[ "$(printf '%s' "$LUA" | jq1 'd["ok"], d["asked"], d["title"], d["rows"], d["tasks"], d.get("task")' 2>&1)" == "(True, 1, 'Lysten HQ: no open tasks', 1, 0, None)" ]]; then echo 0; else echo 1; fi)" "$LUA"
    check "the native action asked the app nothing through the CLI and created no session" "$(if [[ "$(grep -c 'session.select' "$SELECT_LOG")" == "$NSEL" && "$(nsess)" == "$N0" ]]; then echo 0; else echo 1; fi)" "$(cat "$SELECT_LOG")"
    OUT="$("$HQ" home 2>&1)"; RC=$?; check "home: back to the HQ session" "$(if [[ $RC -eq 0 ]] && tail -1 "$SELECT_LOG" | grep -q -- "session_id=$HSID "; then echo 0; else echo 1; fi)" "$OUT"
    check "navigation created no session and changed no ledger byte" "$(if [[ "$(nsess)" == "$N0" && "$(tree_sum "$FLEET_TASK_DIR")" == "$LB" ]]; then echo 0; else echo 1; fi)"
    rx kill "$S2" >/dev/null 2>&1; : > "$SELECT_LOG"
    OUT="$("$HQ" goto fleet/w-two 2>&1)"; RC=$?
    check "goto a worker whose session is gone: error, exit 1, app not asked, nothing created" "$(if [[ $RC -eq 1 ]] && has "$OUT" "no longer exists" && has "$OUT" "Nothing was started" && [[ ! -s "$SELECT_LOG" && "$(nsess)" == $((N0 - 1)) ]]; then echo 0; else echo 1; fi)" "$OUT"
    rx block close -s "$S1" "$B1" >/dev/null 2>&1
    OUT="$("$HQ" goto fleet/w-one 2>&1)"; RC=$?
    check "goto a worker whose block is gone: error, exit 1, app not asked" "$(if [[ $RC -eq 1 ]] && has "$OUT" "is gone" && [[ ! -s "$SELECT_LOG" ]]; then echo 0; else echo 1; fi)" "$OUT"
    unset HQ_REX_CLIENT
    OUT="$(HQ_REX_BIN="$REAL" "$HQ" home 2>&1)"; RC=$?
    check "no Rex app connected: home says so, exit 1" "$(if [[ $RC -eq 1 ]] && has "$OUT" "no Rex app is connected"; then echo 0; else echo 1; fi)" "$OUT"
    OUT="$("$HQ" doctor 2>&1)"; check "doctor: exit 0 on the private server" $? "$OUT"
fi

echo
echo "hq-selftest: $PASS passed, $FAIL failed, $SKIP skipped"
[[ $FAIL -eq 0 ]]
