#!/usr/bin/env bash
#
# fleet-selftest.sh — proves the fleet driver seam end to end with the mock
# backend (LYS-697). Zero external effect: no T3 server, no cmux, no token.
#
# Safety: every launch-worker.sh / fleet-ctl.sh run happens in a SANDBOX copy
# of the kit under a temp dir, in which drivers/t3code.sh and drivers/cmux.sh
# are replaced by tripwires that fail the test if anything ever reaches them.
# So even a selection bug, or the CMUX_* / T3 Code environment this may run
# inside, cannot launch a real worker. Spawn runs set FLEET_BACKEND=mock
# explicitly; selection checks run --plan only, with the detection variables
# controlled per case.
#
# Covers: no backend-specific call in launch-worker.sh (grep); backend
# selection order; --plan is side-effect free; spawn -> prompt -> state
# (working / blocked / done / dead, plus unrecognised -> working) -> output ->
# kill through launch-worker.sh + fleet-ctl.sh; direct-driver refusal;
# fleet-ctl cannot spawn; unsupported exit code; the t3code state-mapping
# table (every t3 status + unknown/empty); drivers/t3code.sh's five operations
# in a second sandbox whose t3/ws-client.mjs is a file-backed stub (no socket,
# T3_WS_URL at the discard port).
#
# Usage: fleet-selftest.sh [--keep]   # --keep skips teardown for inspection

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEEP="${1:-}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fleet-selftest.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
PASSES=0

fail() { echo "SELFTEST FAIL: $*" >&2; exit 1; }
ok()   { PASSES=$((PASSES + 1)); echo "   ok: $*" >&2; }

FAKE_PID=""
cleanup() {
    [[ -n "$FAKE_PID" ]] && kill "$FAKE_PID" 2>/dev/null
    if [[ "$KEEP" != "--keep" ]]; then rm -rf "$WORK"; else echo "kept: $WORK" >&2; fi
}
trap cleanup EXIT

# Never pick up a real token from the keychain via t3/t3.env, and never let
# the caller's environment choose a backend.
export T3CODE_THREADS_TOKEN=selftest-dummy-not-a-token
unset FLEET_BACKEND FLEET_CONTROL_PLANE FLEET_DRIVER_CALLER
# isolate_git — clear every repository-selection variable git honours, so
# `git -C <dir>` really means <dir>. Inherited GIT_DIR / GIT_WORK_TREE (a git
# hook, `git rebase --exec`, a user shell) would otherwise point init / add /
# commit / worktree add at the LIVE repository; -C does not override them.
isolate_git() {
    local vars
    vars="$(git rev-parse --local-env-vars 2>/dev/null || true)"
    # shellcheck disable=SC2086
    [[ -n "$vars" ]] && unset $vars
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
        GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_NAMESPACE \
        GIT_PREFIX GIT_CONFIG_PARAMETERS
}
isolate_git
export FLEET_MOCK_DIR="$WORK/mock-state"

echo "== 1. launch-worker.sh has no backend-specific call" >&2
LW="$KIT_ROOT/bin/launch-worker.sh"
if grep -nE 'ws-client|dispatch\.sh|T3_WS_URL|T3CODE_THREADS_TOKEN|T3_PORT|websocket|api/auth|curl|start-turn' "$LW" >&2; then
    fail "launch-worker.sh names a backend-specific call (lines above)"
fi
# A cmux command invocation: `cmux` in command position on a non-comment line.
if grep -vE '^[[:space:]]*#' "$LW" | grep -nE '(^|[;&|(]|\$\()[[:space:]]*cmux[[:space:]]' >&2; then
    fail "launch-worker.sh invokes cmux (lines above)"
fi
ok "no ws-client / dispatch.sh / T3 URL+token / cmux call"

echo "== 2. sandbox kit with tripwire drivers" >&2
SB="$WORK/kit"
mkdir -p "$SB/bin" "$SB/drivers" "$SB/t3"
cp "$KIT_ROOT/bin/launch-worker.sh" "$KIT_ROOT/bin/fleet-ctl.sh" "$SB/bin/"
cp "$KIT_ROOT/drivers/_contract.sh" "$KIT_ROOT/drivers/mock.sh" "$SB/drivers/"
cp "$KIT_ROOT/t3/t3.env" "$KIT_ROOT/t3/clients.map" "$SB/t3/"
for real in t3code cmux; do
    cat > "$SB/drivers/$real.sh" <<EOF
#!/usr/bin/env bash
echo "SELFTEST TRIPWIRE: drivers/$real.sh was invoked (\$*)" >&2
touch "$WORK/TRIPPED"
exit 99
EOF
done
chmod +x "$SB"/bin/*.sh "$SB"/drivers/*.sh
SB_LW="$SB/bin/launch-worker.sh"
SB_CTL="$SB/bin/fleet-ctl.sh"
ok "sandbox at $SB"

echo "== 3. scratch repo" >&2
# make_scratch_repo DIR — a one-commit repo on main.
make_scratch_repo() {
    mkdir -p "$1"
    git -C "$1" init -q -b main
    echo "# scratch" > "$1/README.md"
    git -C "$1" add . && git -C "$1" -c user.email=selftest@local -c user.name=selftest commit -qm init
}
REPO="$WORK/scratch-repo"
make_scratch_repo "$REPO"
SPEC="$WORK/spec.md"
printf '# selftest spec\nSPEC-MARKER-7f3a\n' > "$SPEC"
LAUNCH_ARGS=(--client selftest --task-slug seam --tier T3 --spec "$SPEC" --repo "$REPO")
ok "scratch repo at $REPO"

echo "== 4. --plan is side-effect free" >&2
snapshot() {
    git -C "$REPO" for-each-ref --format='%(refname) %(objectname)'
    git -C "$REPO" worktree list --porcelain
    git -C "$REPO" status --porcelain
    if [[ -e "$FLEET_MOCK_DIR" ]]; then echo "mock-dir-exists"; find "$FLEET_MOCK_DIR"; fi
}
BEFORE="$(snapshot)"
PLAN_OUT="$(FLEET_BACKEND=mock "$SB_LW" "${LAUNCH_ARGS[@]}" --plan)" || fail "--plan exited non-zero"
AFTER="$(snapshot)"
[[ "$BEFORE" == "$AFTER" ]] || fail "--plan changed state:"$'\n'"before: $BEFORE"$'\n'"after: $AFTER"
grep -qx 'backend: mock' <<<"$PLAN_OUT" || fail "--plan missing 'backend: mock': $PLAN_OUT"
grep -q '^control-plane: mock (explicit FLEET_BACKEND)$' <<<"$PLAN_OUT" || fail "--plan control-plane line: $PLAN_OUT"
grep -qx 'branch: agent/selftest-seam' <<<"$PLAN_OUT" || fail "--plan branch line: $PLAN_OUT"
[[ ! -e "$FLEET_MOCK_DIR" ]] || fail "--plan created the mock state dir"
ok "--plan touched nothing and resolved backend mock"

echo "== 5. backend selection order (--plan only)" >&2
# plan_backend [VAR=value ...] — the backend a clean environment plus the
# given variables resolves to; prints 'exit:<rc>' when it fails.
plan_backend() {
    local out rc=0
    out="$(env -u FLEET_BACKEND -u FLEET_CONTROL_PLANE -u CMUX_WORKSPACE_ID \
        -u CMUX_SURFACE_ID -u __CFBundleIdentifier "$@" \
        "$SB_LW" "${LAUNCH_ARGS[@]}" --plan 2>/dev/null)" || rc=$?
    if [[ $rc -ne 0 ]]; then echo "exit:$rc"; return 0; fi
    sed -n 's/^backend: //p' <<<"$out"
}
expect_backend() {
    local want="$1" got; shift
    got="$(plan_backend "$@")"
    [[ "$got" == "$want" ]] || fail "selection with [$*] -> '$got', expected '$want'"
    ok "selection [${*:-clean env}] -> $want"
}
expect_backend t3code
expect_backend cmux   CMUX_WORKSPACE_ID=ws-selftest
expect_backend cmux   CMUX_SURFACE_ID=sf-selftest
expect_backend t3code __CFBundleIdentifier=com.t3tools.t3code
expect_backend t3code FLEET_CONTROL_PLANE=t3 CMUX_WORKSPACE_ID=ws-selftest
expect_backend cmux   FLEET_CONTROL_PLANE=cmux __CFBundleIdentifier=com.t3tools.t3code
expect_backend mock   FLEET_BACKEND=mock FLEET_CONTROL_PLANE=t3 CMUX_WORKSPACE_ID=ws-selftest
expect_backend cmux   FLEET_BACKEND=cmux
expect_backend exit:2 FLEET_BACKEND=bogus
expect_backend exit:2 FLEET_BACKEND=../bin/launch-worker
expect_backend exit:2 FLEET_CONTROL_PLANE=bogus
mv "$SB/drivers/mock.sh" "$SB/drivers/mock.sh.away"
expect_backend exit:2 FLEET_BACKEND=mock
mv "$SB/drivers/mock.sh.away" "$SB/drivers/mock.sh"

echo "== 6. spawn via launch-worker.sh (FLEET_BACKEND=mock)" >&2
SPAWN_OUT="$(FLEET_BACKEND=mock "$SB_LW" "${LAUNCH_ARGS[@]}")" || fail "mock spawn exited non-zero: $SPAWN_OUT"
echo "$SPAWN_OUT" | sed 's/^/   | /' >&2
line() { sed -n "s/^$1: //p" <<<"$SPAWN_OUT" | head -1; }
[[ "$(sed -n 1p <<<"$SPAWN_OUT")" == "control-plane: mock (explicit FLEET_BACKEND)" ]] || fail "first line is not control-plane"
[[ "$(line backend)" == "mock" ]] || fail "backend line"
HANDLE="$(line handle)"
[[ "$HANDLE" == mock:?* ]] || fail "handle '$HANDLE' lacks mock: prefix"
WT="$(line worktree)"
[[ -d "$WT" ]] || fail "reported worktree does not exist: $WT"
[[ "$(git -C "$WT" rev-parse --abbrev-ref HEAD)" == "agent/selftest-seam" ]] || fail "worktree not on agent/selftest-seam"
[[ "$(line branch)" == "agent/selftest-seam" ]] || fail "branch line"
[[ "$(line base)" == "main" ]] || fail "base line"
T3_PIN="$(. "$SB/t3/t3.env"; echo "$T3_TIER_T3_INSTANCE/$T3_TIER_T3_MODEL")"
[[ "$(line model)" == "$T3_PIN" ]] || fail "model line '$(line model)' is not the tier T3 pin '$T3_PIN'"
ok "spawned $HANDLE, worktree $WT reported and real"

if FLEET_BACKEND=mock "$SB_LW" "${LAUNCH_ARGS[@]}" >/dev/null 2>"$WORK/respawn.err"; then
    fail "second spawn on an existing branch succeeded"
fi
grep -q 'branch already exists' "$WORK/respawn.err" || fail "second spawn refused for the wrong reason: $(cat "$WORK/respawn.err")"
ok "spawn refuses an existing branch"

echo "== 6b. inherited GIT_DIR / GIT_WORK_TREE cannot reach another repo" >&2
# Decoys are throwaway repos in this temp dir — never a real repository.
# decoy_fingerprint DIR — HEAD, every ref, and the index bytes.
decoy_fingerprint() {
    git -C "$1" for-each-ref --format='%(refname) %(objectname)'
    git -C "$1" rev-parse HEAD
    shasum "$1/.git/index"
}
DECOY="$WORK/decoy-repo"
make_scratch_repo "$DECOY"
echo "untracked decoy file" > "$DECOY/decoy-untracked.txt"
DECOY_BEFORE="$(decoy_fingerprint "$DECOY")"

# Control: without isolation the exposure is real (proves the check bites).
CONTROL="$WORK/decoy-control"
make_scratch_repo "$CONTROL"
echo "untracked control file" > "$CONTROL/control-untracked.txt"
CONTROL_BEFORE="$(decoy_fingerprint "$CONTROL")"
( export GIT_DIR="$CONTROL/.git" GIT_WORK_TREE="$CONTROL"
  make_scratch_repo "$WORK/nested-unisolated" ) >/dev/null 2>&1 || true
[[ "$(decoy_fingerprint "$CONTROL")" != "$CONTROL_BEFORE" ]] \
    || fail "control: unisolated scratch setup did not touch the GIT_DIR repo — this check proves nothing"
ok "control: without isolate_git, scratch setup commits into the inherited GIT_DIR repo"

# Scratch setup, as the top of this script runs it: inherited vars, then isolate_git.
( export GIT_DIR="$DECOY/.git" GIT_WORK_TREE="$DECOY" GIT_INDEX_FILE="$DECOY/.git/index"
  isolate_git
  make_scratch_repo "$WORK/nested-isolated" ) >/dev/null 2>&1 || fail "isolated scratch setup failed"
[[ "$(decoy_fingerprint "$DECOY")" == "$DECOY_BEFORE" ]] || fail "isolated scratch setup changed the decoy repo"
[[ "$(git -C "$WORK/nested-isolated" log --format=%s)" == "init" ]] || fail "isolated scratch setup did not build its own repo"
ok "scratch setup with inherited GIT_DIR/GIT_WORK_TREE left the decoy's HEAD, refs and index unchanged"

# mock spawn (git worktree add) with the vars inherited through launch-worker.sh.
GIT_DIR="$DECOY/.git" GIT_WORK_TREE="$DECOY" FLEET_BACKEND=mock \
    "$SB_LW" --client selftest --task-slug gitenv --tier T3 --spec "$SPEC" --repo "$REPO" >/dev/null \
    || fail "mock spawn with inherited GIT_DIR failed"
[[ "$(decoy_fingerprint "$DECOY")" == "$DECOY_BEFORE" ]] || fail "mock spawn changed the decoy repo"
git -C "$REPO" show-ref --verify --quiet refs/heads/agent/selftest-gitenv || fail "mock spawn did not branch in the target repo"
ok "mock spawn with inherited GIT_DIR/GIT_WORK_TREE branched the target repo, not the decoy"

echo "== 7. prompt / state / output / kill via fleet-ctl.sh" >&2
MOCK_STATE="$FLEET_MOCK_DIR/${HANDLE#mock:}/state"
expect_state() {
    local got
    got="$("$SB_CTL" state "$HANDLE")" || fail "state exited non-zero"
    [[ "$got" == "$1" ]] || fail "state '$got', expected '$1' ($2)"
    ok "state -> $1 ($2)"
}
expect_state working "fresh spawn"
"$SB_CTL" prompt "$HANDLE" "selftest follow-up turn" || fail "prompt failed"
echo "stdin turn" | "$SB_CTL" prompt "$HANDLE" - || fail "prompt from stdin failed"
OUTPUT="$("$SB_CTL" output "$HANDLE")" || fail "output failed"
grep -q 'SPEC-MARKER-7f3a' <<<"$OUTPUT" || fail "output lacks the spec"
grep -q 'selftest follow-up turn' <<<"$OUTPUT" || fail "output lacks the prompt"
grep -q 'stdin turn' <<<"$OUTPUT" || fail "output lacks the stdin prompt"
ok "prompt (arg + stdin) delivered; output shows spec and both turns"
echo blocked > "$MOCK_STATE";   expect_state blocked "backend reports a permission prompt"
echo done > "$MOCK_STATE";      expect_state done    "backend reports the turn finished"
echo frobnicated > "$MOCK_STATE"; expect_state working "unrecognised report"
: > "$MOCK_STATE";              expect_state working "empty report"
echo working > "$MOCK_STATE"
"$SB_CTL" kill "$HANDLE" || fail "kill failed"
expect_state dead "after kill"
"$SB_CTL" kill "$HANDLE" || fail "second kill not idempotent"
ok "kill is idempotent"
[[ -d "$WT" ]] || fail "kill removed the worktree (closeout.sh's job)"
ok "kill left the worktree for closeout"
rc=0; "$SB_CTL" prompt "$HANDLE" "too late" 2>/dev/null || rc=$?
[[ $rc -eq 1 ]] || fail "prompt to a dead worker -> exit $rc, expected 1"
ok "prompt to a dead worker fails (exit 1)"
expect_state_handle() {
    local got
    got="$("$SB_CTL" state "$1")" || fail "state $1 exited non-zero"
    [[ "$got" == "$2" ]] || fail "state $1 -> '$got', expected '$2'"
    ok "state $1 -> $2"
}
expect_state_handle mock:w.doesnotexist dead

echo "== 8. entry-point and refusal rules" >&2
expect_rc() {   # expect_rc WANT DESCRIPTION CMD...
    local want="$1" desc="$2" rc=0; shift 2
    "$@" >/dev/null 2>"$WORK/rc.err" || rc=$?
    [[ $rc -eq $want ]] || fail "$desc -> exit $rc, expected $want ($(cat "$WORK/rc.err"))"
    ok "$desc -> exit $want"
}
expect_rc 4 "mock driver state invoked directly" env -u FLEET_DRIVER_CALLER "$SB/drivers/mock.sh" state "$HANDLE"
grep -q '^refused: .*fleet-ctl.sh' "$WORK/rc.err" || fail "direct-driver refusal does not say why"
expect_rc 4 "mock driver spawn invoked directly" env -u FLEET_DRIVER_CALLER "$SB/drivers/mock.sh" spawn --repo "$REPO"
grep -q '^refused: .*launch-worker.sh' "$WORK/rc.err" || fail "direct spawn refusal does not say why"
expect_rc 4 "mock driver spawn with caller=fleet-ctl" env FLEET_DRIVER_CALLER=fleet-ctl "$SB/drivers/mock.sh" spawn --repo "$REPO"
expect_rc 2 "fleet-ctl.sh spawn" "$SB_CTL" spawn "$HANDLE"
expect_rc 2 "fleet-ctl.sh with unknown backend prefix" "$SB_CTL" state "bogus:123"
expect_rc 2 "fleet-ctl.sh with no prefix" "$SB_CTL" state "123"
expect_rc 2 "fleet-ctl.sh with path-traversal id" "$SB_CTL" state "mock:.."
expect_rc 2 "fleet-ctl.sh unknown op" "$SB_CTL" frob "$HANDLE"
expect_rc 3 "fleet_unsupported helper" bash -c "source '$SB/drivers/_contract.sh'; fleet_unsupported mock output 'selftest'"
grep -qx 'unsupported: mock output — selftest' "$WORK/rc.err" || fail "unsupported message format: $(cat "$WORK/rc.err")"

[[ ! -e "$WORK/TRIPPED" ]] || fail "a real driver (t3code/cmux) tripwire fired"
ok "no real driver was invoked"

echo "== 9. t3code state mapping (pure function, no socket)" >&2
# Every OrchestrationV2ShellThreadStatus at the t3 pin ("idle" + RunStatus).
T3_STATUSES="idle preparing queued starting running waiting completed interrupted failed cancelled rolled_back"
# map ARGS... — t3code_map_state from the REAL driver, sourced in a subshell
# (sourcing defines the function only; nothing runs).
map() {
    # shellcheck source=../drivers/t3code.sh
    ( source "$KIT_ROOT/drivers/t3code.sh"; t3code_map_state "$@" )
}
expect_map() {   # expect_map WANT FOUND ARCHIVED DELETED STATUS REQ_KIND REQ_BLOCKING AUTORESUME [TASK...]
    local want="$1" got; shift
    got="$(map "$@")"
    [[ "$got" == "$want" ]] || fail "t3code_map_state $* -> '$got', expected '$want'"
}
for st in $T3_STATUSES; do
    case "$st" in completed) want=done ;; failed) want=dead ;; *) want=working ;; esac
    expect_map "$want" true false false "$st" "" true false
    grep -qE "^#[[:space:]]+${st}[[:space:]]" "$KIT_ROOT/drivers/t3code.sh" \
        || fail "drivers/t3code.sh mapping table comment does not list status '$st'"
done
ok "all 11 statuses: completed -> done, failed -> dead, the other 9 -> working; each listed in the driver's table"
expect_map working true false false "" "" true false
expect_map working true false false frobnicated "" true false
ok "empty / unknown status -> working"
# Request kinds (upstream agentAwareness.ts resolveThreadAwarenessPhaseV2:
# every pending kind except auth_refresh is waiting on the user).
for kind in command file-read file-change mcp-elicitation permission dynamic_tool_call user_input; do
    expect_map blocked true false false running "$kind" true false
done
expect_map blocked true false false completed command true false
ok "user request kinds (command, file-read, file-change, mcp-elicitation, permission, dynamic_tool_call, user_input) -> blocked, even over completed"
expect_map working true false false running auth_refresh true false
expect_map done true false false completed auth_refresh true false
ok "auth_refresh request -> falls through to status (running -> working, completed -> done), never blocked"
expect_map working true false false running frobnicated_kind true false
ok "unknown request kind -> falls through (working), never guessed blocked"
expect_map working true false false running user_input false false
ok "non-blocking (async) request -> falls through to status"
# Background work (upstream backgroundWorkHoldsCompletion).
expect_map working true false false completed "" true false subagent:false
expect_map working true false false completed "" true false background_task:false
expect_map working true false false completed "" true false command:true
expect_map working true false false completed "" true false monitor:true
expect_map working true false false completed "" true false command:false subagent:false
ok "completed + subagent / background_task / awaited command or monitor -> working (holds completion)"
expect_map done true false false completed "" true false command:false
expect_map done true false false completed "" true false monitor:false
expect_map done true false false completed "" true false command:false monitor:false
ok "completed + only un-awaited command / monitor (dev server, watchdog) -> done"
expect_map working true false false failed "" true true
ok "failed with an auto-resuming usage-limit recovery -> working"
expect_map dead false false false running "" true false
expect_map dead true true false completed "" true false
expect_map dead true false true running command true false
expect_map dead "" "" "" "" "" "" ""
ok "missing / archived / deleted thread -> dead, whatever its status"
# shellcheck source=../drivers/_contract.sh
( source "$KIT_ROOT/drivers/_contract.sh"
  for good in 1 3774 65535; do fleet_valid_port "$good" || exit 1; done
  for bad in 0 03773 00 70000 65536 abc "3774 " +3774 0x0EBD ""; do fleet_valid_port "$bad" && exit 1; done
  exit 0 ) || fail "fleet_valid_port accepts a non-canonical port or rejects a valid one"
ok "fleet_valid_port: canonical decimal 1-65535 only (03773, 0x.., +n, spaces rejected)"

echo "== 10. drivers/t3code.sh against a stub ws-client (sandbox, no socket)" >&2
# Real launch-worker.sh / fleet-ctl.sh / t3code.sh; t3/ws-client.mjs replaced by
# a stub that answers from files. T3_WS_URL points at the discard port so even
# the failure-triage curl reaches nothing.
SB3="$WORK/kit-t3stub"
mkdir -p "$SB3/bin" "$SB3/drivers" "$SB3/t3"
cp "$KIT_ROOT/bin/launch-worker.sh" "$KIT_ROOT/bin/fleet-ctl.sh" "$SB3/bin/"
cp "$KIT_ROOT/drivers/_contract.sh" "$KIT_ROOT/drivers/t3code.sh" "$SB3/drivers/"
cp "$KIT_ROOT/t3/t3.env" "$KIT_ROOT/t3/clients.map" "$SB3/t3/"
STUB="$WORK/t3stub"
mkdir -p "$STUB"
cat > "$SB3/t3/ws-client.mjs" <<'STUBJS'
// selftest stub: answers <sub>.json from T3STUB_DIR, exit code from <sub>.rc,
// logs argv (and any --text-file body) to T3STUB_DIR/calls.
import { appendFileSync, existsSync, readFileSync } from "node:fs";
const dir = process.env.T3STUB_DIR;
const [sub, ...rest] = process.argv.slice(2);
appendFileSync(`${dir}/calls`, `${sub} ${rest.join(" ")}\n`);
const tf = rest.indexOf("--text-file");
if (tf >= 0) appendFileSync(`${dir}/calls`, `text: ${readFileSync(rest[tf + 1], "utf8")}\n`);
if (existsSync(`${dir}/${sub}.json`)) process.stdout.write(readFileSync(`${dir}/${sub}.json`, "utf8"));
// exitCode, not process.exit(): exiting would truncate a large write to a pipe.
process.exitCode = existsSync(`${dir}/${sub}.rc`) ? Number(readFileSync(`${dir}/${sub}.rc`, "utf8")) : 0;
STUBJS
chmod +x "$SB3"/bin/*.sh "$SB3"/drivers/*.sh
PIN="$(. "$SB3/t3/t3.env"; echo "$T3_VERSION")"
t3run() { env T3STUB_DIR="$STUB" T3_WS_URL=http://127.0.0.1:9 T3CODE_HOME="$WORK/t3home-empty" "$@"; }
stub() { printf '%s\n' "$2" > "$STUB/$1.json"; }
REPO3="$WORK/scratch-repo-t3"
make_scratch_repo "$REPO3"

stub probe "{\"ok\":true,\"serverVersion\":\"$PIN\"}"
stub start-turn '{"threadId":"thread-stub-1","worktreePath":"/stub/wt","status":null,"lastError":null}'
SPAWN3="$(t3run env FLEET_BACKEND=t3code "$SB3/bin/launch-worker.sh" --client selftest --task-slug t3stub \
    --tier T3 --spec "$SPEC" --repo "$REPO3" 2>"$WORK/t3spawn.err")" \
    || fail "t3code spawn with no reported run status exited non-zero (the LYS-697 quirk): $(cat "$WORK/t3spawn.err")"
grep -qx 'handle: t3code:thread-stub-1' <<<"$SPAWN3" || fail "spawn handle line: $SPAWN3"
grep -qx 'worktree: /stub/wt' <<<"$SPAWN3" || fail "spawn worktree line: $SPAWN3"
if grep -q '^session:' <<<"$SPAWN3"; then fail "spawn printed a session line with no status"; fi
if grep -q 'T3 VERSION' "$WORK/t3spawn.err"; then fail "drift warning with matching versions"; fi
grep -q -- '--start-from-origin' "$STUB/calls" || fail "spawn did not ask for startFromOrigin"
ok "spawn with no run status exits 0 with handle + worktree (quirk fixed); no warning when versions match"

stub start-turn '{"threadId":"thread-stub-2","worktreePath":"/stub/wt2","status":"running","lastError":null}'
stub probe '{"ok":true,"serverVersion":"9.9.9-selftest"}'
SPAWN3="$(t3run env FLEET_BACKEND=t3code "$SB3/bin/launch-worker.sh" --client selftest --task-slug t3drift \
    --tier T3 --spec "$SPEC" --repo "$REPO3" 2>"$WORK/t3drift.err")" || fail "drifted spawn refused (must only warn)"
grep -q "T3 VERSION DRIFT" "$WORK/t3drift.err" && grep -q "t3@9.9.9-selftest" "$WORK/t3drift.err" \
    && grep -q "t3@$PIN" "$WORK/t3drift.err" && grep -q "bin/t3-bump.sh" "$WORK/t3drift.err" \
    || fail "drift warning missing or incomplete: $(cat "$WORK/t3drift.err")"
grep -qx 'session: running' <<<"$SPAWN3" || fail "session line: $SPAWN3"
ok "version drift -> loud warning naming both versions + bin/t3-bump.sh, launch continues"

echo 1 > "$STUB/probe.rc"; : > "$STUB/probe.json"
t3run env FLEET_BACKEND=t3code "$SB3/bin/launch-worker.sh" --client selftest --task-slug t3unknown --tier T3 \
    --spec "$SPEC" --repo "$REPO3" >/dev/null 2>"$WORK/t3unknown.err" || fail "spawn with unknown server version refused"
grep -q "T3 VERSION UNKNOWN" "$WORK/t3unknown.err" || fail "no unknown-version warning: $(cat "$WORK/t3unknown.err")"
rm -f "$STUB/probe.rc"
ok "unreadable server version -> warning, launch continues"

stub probe "{\"ok\":true,\"serverVersion\":\"$PIN\"}"
stub start-turn '{"threadId":"thread-stub-3","worktreePath":"/stub/wt3","status":"failed","lastError":"provider exploded"}'
rc=0; SPAWN3="$(t3run env FLEET_BACKEND=t3code "$SB3/bin/launch-worker.sh" --client selftest --task-slug t3fail \
    --tier T3 --spec "$SPEC" --repo "$REPO3" 2>"$WORK/t3fail.err")" || rc=$?
[[ $rc -eq 1 ]] || fail "failed-run spawn -> exit $rc, expected 1"
grep -qx 'handle: t3code:thread-stub-3' <<<"$SPAWN3" || fail "degraded spawn did not record its handle: $SPAWN3"
grep -q 'PROVIDER-layer — provider exploded' "$WORK/t3fail.err" || fail "no provider-layer triage: $(cat "$WORK/t3fail.err")"
ok "spawn whose first run failed -> exit 1, handle still recorded, PROVIDER-layer triage"

H3=t3code:thread-stub-1
expect_t3state() {   # expect_t3state WANT DESCRIPTION THREAD-STATE-JSON
    local got
    stub thread-state "$3"
    got="$(t3run "$SB3/bin/fleet-ctl.sh" state "$H3")" || fail "t3code state exited non-zero ($2)"
    [[ "$got" == "$1" ]] || fail "t3code state '$got', expected '$1' ($2)"
    ok "t3code state -> $1 ($2)"
}
expect_t3state working "running run" '{"found":true,"archived":false,"deleted":false,"status":"running","pendingRuntimeRequest":null}'
expect_t3state working "waiting = post-turn capture, not a user wait" '{"found":true,"archived":false,"deleted":false,"status":"waiting","pendingRuntimeRequest":null}'
expect_t3state blocked "approval request" '{"found":true,"archived":false,"deleted":false,"status":"running","pendingRuntimeRequest":{"kind":"command","blocking":true}}'
expect_t3state blocked "user-input request, blocking absent (older server)" '{"found":true,"archived":false,"deleted":false,"status":"running","pendingRuntimeRequest":{"kind":"user_input"}}'
expect_t3state working "non-blocking async question" '{"found":true,"archived":false,"deleted":false,"status":"running","pendingRuntimeRequest":{"kind":"user_input","blocking":false}}'
expect_t3state done "completed run" '{"found":true,"archived":false,"deleted":false,"status":"completed","pendingRuntimeRequest":null}'
expect_t3state dead "failed run" '{"found":true,"archived":false,"deleted":false,"status":"failed","pendingRuntimeRequest":null,"autoResumePending":false}'
expect_t3state working "failed run, usage-limit auto-resume pending" '{"found":true,"archived":false,"deleted":false,"status":"failed","pendingRuntimeRequest":null,"autoResumePending":true}'
expect_t3state dead "archived thread" '{"found":true,"archived":true,"deleted":false,"status":"completed","pendingRuntimeRequest":null}'
expect_t3state dead "thread missing" '{"threadId":"thread-stub-1","found":false}'
expect_t3state working "auth_refresh request is not a user wait" '{"found":true,"archived":false,"deleted":false,"status":"running","pendingRuntimeRequest":{"kind":"auth_refresh","blocking":true}}'
expect_t3state working "unknown request kind" '{"found":true,"archived":false,"deleted":false,"status":"running","pendingRuntimeRequest":{"kind":"future_kind","blocking":true}}'
expect_t3state blocked "permission request" '{"found":true,"archived":false,"deleted":false,"status":"running","pendingRuntimeRequest":{"kind":"permission","blocking":true}}'
expect_t3state working "completed run with a running subagent" '{"found":true,"archived":false,"deleted":false,"status":"completed","pendingRuntimeRequest":null,"pendingBackgroundTasks":[{"kind":"command","awaited":false},{"kind":"subagent","awaited":false}]}'
expect_t3state working "completed run with an awaited command" '{"found":true,"archived":false,"deleted":false,"status":"completed","pendingRuntimeRequest":null,"pendingBackgroundTasks":[{"kind":"command","awaited":true}]}'
expect_t3state done "completed run with only a dev-server command" '{"found":true,"archived":false,"deleted":false,"status":"completed","pendingRuntimeRequest":null,"pendingBackgroundTasks":[{"kind":"command","awaited":false},{"kind":"monitor","awaited":false}]}'
echo 1 > "$STUB/thread-state.rc"
rc=0; t3run "$SB3/bin/fleet-ctl.sh" state "$H3" >/dev/null 2>&1 || rc=$?
[[ $rc -eq 1 ]] || fail "t3code state with the backend call failing -> exit $rc, expected 1 (never a guessed state)"
rm -f "$STUB/thread-state.rc"
ok "t3code state when the backend call fails -> exit 1, no state word"

: > "$STUB/calls"
t3run "$SB3/bin/fleet-ctl.sh" prompt "$H3" "selftest t3 follow-up" || fail "t3code prompt failed"
grep -q '^send-turn --thread-id thread-stub-1 --text-file ' "$STUB/calls" || fail "prompt did not call send-turn: $(cat "$STUB/calls")"
grep -q '^text: selftest t3 follow-up$' "$STUB/calls" || fail "prompt text not delivered: $(cat "$STUB/calls")"
echo 1 > "$STUB/send-turn.rc"
rc=0; t3run "$SB3/bin/fleet-ctl.sh" prompt "$H3" "x" 2>/dev/null || rc=$?
[[ $rc -eq 1 ]] || fail "t3code prompt failure -> exit $rc, expected 1"
rm -f "$STUB/send-turn.rc"
t3run "$SB3/bin/fleet-ctl.sh" kill "$H3" || fail "t3code kill failed"
grep -q '^stop-thread --thread-id thread-stub-1 --archive$' "$STUB/calls" || fail "kill did not stop+archive: $(cat "$STUB/calls")"
ok "prompt -> send-turn with the text (failure -> exit 1); kill -> stop-thread --archive"
stub thread-output '{"threadId":"thread-stub-1","found":true,"title":"selftest/t3stub","runs":[{"ordinal":1,"status":"running"}],"items":[{"type":"user_message","status":"completed","text":"SPEC-MARKER-7f3a"},{"type":"reasoning","text":"HIDDEN-REASONING"},{"type":"assistant_message","status":"completed","text":"ASSISTANT-MARKER"},{"type":"command_execution","status":"completed","title":"Run tests","command":"npm test"},{"type":"user_message","status":"pending","text":"QUEUED-MARKER"}]}'
OUT3="$(t3run "$SB3/bin/fleet-ctl.sh" output "$H3")" || fail "t3code output failed"
grep -q 'SPEC-MARKER-7f3a' <<<"$OUT3" && grep -q 'ASSISTANT-MARKER' <<<"$OUT3" && grep -q 'npm test' <<<"$OUT3" \
    && grep -q '^\[user (pending)\]$' <<<"$OUT3" || fail "output rendering: $OUT3"
if grep -q 'HIDDEN-REASONING' <<<"$OUT3"; then fail "output includes reasoning bodies"; fi
stub thread-output '{"threadId":"thread-stub-1","found":false}'
rc=0; t3run "$SB3/bin/fleet-ctl.sh" output "$H3" >/dev/null 2>&1 || rc=$?
[[ $rc -eq 1 ]] || fail "output of a missing thread -> exit $rc, expected 1"
ok "output renders user/assistant/tool items and pending turns, hides reasoning; missing thread -> exit 1"
# A transcript larger than ARG_MAX (1 MiB on macOS) must render: ws-client
# responses reach python on stdin, never argv.
python3 -c '
import json, sys
big = "x" * 1_700_000
print(json.dumps({"threadId": "thread-stub-1", "found": True, "title": "big", "runs": [],
    "items": [{"type": "assistant_message", "status": "completed", "text": big},
              {"type": "user_message", "status": "completed", "text": "BIG-END-MARKER"}]}))
' > "$STUB/thread-output.json"
BIG_BYTES="$(wc -c < "$STUB/thread-output.json" | tr -d ' ')"
(( BIG_BYTES > 1500000 )) || fail "big transcript fixture is only $BIG_BYTES bytes"
# Control: the same JSON as one argv really does exceed the limit here.
if python3 -c 'pass' "$(cat "$STUB/thread-output.json")" 2>/dev/null; then
    fail "control: a ${BIG_BYTES}-byte argv did not fail — this check proves nothing"
fi
BIGOUT="$WORK/big-output.txt"
t3run "$SB3/bin/fleet-ctl.sh" output "$H3" > "$BIGOUT" || fail "output of a ${BIG_BYTES}-byte transcript failed"
tail -1 "$BIGOUT" | grep -qx 'BIG-END-MARKER' || fail "big transcript truncated"
(( $(wc -c < "$BIGOUT") > 1700000 )) || fail "big transcript body missing"
ok "output renders a ${BIG_BYTES}-byte transcript (control: the same JSON as argv fails with ARG_MAX)"
expect_rc 2 "t3code handle with a malformed id" t3run "$SB3/bin/fleet-ctl.sh" state 't3code:bad id;rm'
expect_rc 4 "t3code driver state invoked directly" env -u FLEET_DRIVER_CALLER "$SB3/drivers/t3code.sh" state "$H3"

echo "== 11. prompt '-' streams stdin through fleet-ctl (no ARG_MAX)" >&2
BIGP="$WORK/big-prompt.txt"
python3 -c 'import sys; sys.stdout.write("p" * 1_600_000 + "\nBIG-PROMPT-END-MARKER")' > "$BIGP"
SPAWN_BIG="$(FLEET_BACKEND=mock "$SB_LW" --client selftest --task-slug bigprompt --tier T3 --spec "$SPEC" --repo "$REPO")" \
    || fail "mock spawn for the big-prompt check failed"
HB="$(sed -n 's/^handle: //p' <<<"$SPAWN_BIG")"
"$SB_CTL" prompt "$HB" - < "$BIGP" || fail "fleet-ctl prompt $HB - with a $(wc -c < "$BIGP" | tr -d ' ')-byte stdin failed"
"$SB_CTL" output "$HB" | grep -q 'BIG-PROMPT-END-MARKER' || fail "big stdin prompt did not reach the transcript"
"$SB_CTL" prompt "$HB" "literal turn still works" || fail "literal prompt argument broke"
"$SB_CTL" output "$HB" | grep -q '^\[prompt\] literal turn still works$' || fail "literal prompt not in transcript"
ok "fleet-ctl prompt mock:<id> - carries a 1.6 MB stdin prompt to the transcript; literal text still works"
: > "$STUB/calls"
t3run "$SB3/bin/fleet-ctl.sh" prompt "$H3" - < "$BIGP" || fail "t3code prompt from a big stdin failed"
grep -q 'BIG-PROMPT-END-MARKER' "$STUB/calls" || fail "t3code prompt did not pass stdin into its text file"
ok "t3code prompt '-' reads stdin straight into its temp file (1.6 MB)"
[[ ! -e "$WORK/TRIPPED" ]] || fail "a real driver (t3code/cmux) tripwire fired"

echo "== 12. t3code kill: real ws-client stop-thread against a fake T3 server" >&2
# The fake server (node built-ins only) speaks just enough of the 0.1.8 wire
# protocol — ticket, /ws upgrade with orchestrationProtocol=2, effect/rpc JSON
# frames — and plays a scripted thread: `before`, then `afterStop` once it
# receives thread.stop / run.interrupt, `afterForce` after forceStopThread;
# archive moves the thread to the archived snapshot. It logs every command.
# Loopback, ephemeral port: never the live server.
SB4="$WORK/kit-t3fake"
mkdir -p "$SB4/bin" "$SB4/drivers" "$SB4/t3"
cp "$KIT_ROOT/bin/fleet-ctl.sh" "$SB4/bin/"
cp "$KIT_ROOT/drivers/_contract.sh" "$KIT_ROOT/drivers/t3code.sh" "$SB4/drivers/"
cp "$KIT_ROOT/t3/t3.env" "$KIT_ROOT/t3/ws-client.mjs" "$SB4/t3/"
chmod +x "$SB4"/bin/*.sh "$SB4"/drivers/*.sh
FAKE="$WORK/t3fake.mjs"
cat > "$FAKE" <<'FAKEJS'
import http from "node:http";
import crypto from "node:crypto";
import fs from "node:fs";
const [scenarioFile, logFile, portFile] = process.argv.slice(2);
let sc, thread, archived, seq = 0;
const load = () => { sc = JSON.parse(fs.readFileSync(scenarioFile, "utf8")); thread = sc.before; archived = false; };
load();
process.on("SIGHUP", load);
const log = (line) => fs.appendFileSync(logFile, line + "\n");
const srv = http.createServer((req, res) => {
  if (req.method === "POST" && req.url.startsWith("/api/auth/websocket-ticket")) {
    res.setHeader("content-type", "application/json");
    res.end(JSON.stringify({ ticket: "fake-ticket", expiresAt: new Date(Date.now() + 60000).toISOString() }));
    return;
  }
  res.statusCode = 404; res.end();
});
srv.on("upgrade", (req, sock) => {
  const u = new URL(req.url, "http://x");
  if (u.pathname !== "/ws" || u.searchParams.get("orchestrationProtocol") !== "2") {
    sock.end("HTTP/1.1 426 Upgrade Required\r\n\r\n"); return;
  }
  const accept = crypto.createHash("sha1")
    .update(req.headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64");
  sock.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
    + `Sec-WebSocket-Accept: ${accept}\r\n\r\n`);
  const send = (obj) => {
    const p = Buffer.from(JSON.stringify(obj));
    let h;
    if (p.length < 126) h = Buffer.from([0x81, p.length]);
    else if (p.length < 65536) { h = Buffer.alloc(4); h[0] = 0x81; h[1] = 126; h.writeUInt16BE(p.length, 2); }
    else { h = Buffer.alloc(10); h[0] = 0x81; h[1] = 127; h.writeBigUInt64BE(BigInt(p.length), 2); }
    sock.write(Buffer.concat([h, p]));
  };
  let buf = Buffer.alloc(0);
  sock.on("data", (d) => {
    buf = Buffer.concat([buf, d]);
    for (;;) {
      if (buf.length < 2) return;
      const op = buf[0] & 0x0f;
      let len = buf[1] & 0x7f, off = 2;
      if (len === 126) { if (buf.length < 4) return; len = buf.readUInt16BE(2); off = 4; }
      else if (len === 127) { if (buf.length < 10) return; len = Number(buf.readBigUInt64BE(2)); off = 10; }
      const masked = (buf[1] & 0x80) !== 0, maskOff = off;
      if (masked) off += 4;
      if (buf.length < off + len) return;
      let p = buf.subarray(off, off + len);
      if (masked) { const m = buf.subarray(maskOff, maskOff + 4); p = Buffer.from(p.map((b, i) => b ^ m[i % 4])); }
      buf = buf.subarray(off + len);
      if (op === 8) { sock.end(); return; }
      if (op === 1) handle(JSON.parse(p.toString()), send);
    }
  });
  sock.on("error", () => {});
});
function handle(msg, send) {
  if (msg._tag !== "Request") return;
  const ok = (value) => send({ _tag: "Exit", requestId: msg.id, exit: { _tag: "Success", value } });
  switch (msg.tag) {
    case "server.getConfig":
      return ok({ environment: { serverVersion: "0.1.8", capabilities: sc.caps } });
    case "orchestration.subscribeShell":
      return send({ _tag: "Chunk", requestId: msg.id, values: [{ kind: "snapshot", snapshot: {
        schemaVersion: 2, snapshotSequence: seq, projects: [], archivedThreads: [],
        threads: archived ? [] : [thread] } }] });
    case "orchestration.getArchivedShellSnapshot":
      return ok({ snapshotSequence: seq, projects: [],
        threads: archived ? [{ ...thread, archivedAt: "2026-11-12T00:00:00.000Z" }] : [] });
    case "orchestration.forceStopThread":
      log("forceStopThread"); thread = { ...thread, ...(sc.afterForce ?? {}) };
      return ok({ outcome: "released", sharedWithThreadIds: [] });
    case "orchestration.dispatchCommand": {
      const t = msg.payload.type;
      log(t);
      if (t === "thread.stop" || t === "run.interrupt") thread = { ...thread, ...(sc.afterStop ?? {}) };
      if (t === "thread.archive") archived = true;
      return ok({ sequence: ++seq });
    }
    default:
      return send({ _tag: "Exit", requestId: msg.id, exit: { _tag: "Failure", cause: [{ _tag: "Fail", error: { message: `fake: unsupported ${msg.tag}` } }] } });
  }
}
srv.listen(0, "127.0.0.1", () => fs.writeFileSync(portFile, String(srv.address().port)));
FAKEJS
FAKE_LOG="$WORK/fake.log"; FAKE_PORT_FILE="$WORK/fake.port"; SCEN="$WORK/scenario.json"
# fake_thread JSON-FIELDS — a 0.1.8 shell row for thread-fake-1 with overrides.
fake_thread() {
    printf '{"id":"thread-fake-1","title":"fake","status":"completed","activeRunId":null,"activityRunStatus":null,"pendingRuntimeRequest":null,"pendingBackgroundTasks":[],"archivedAt":null,"deletedAt":null%s}' "${1:+,$1}"
}
start_fake() {   # start_fake SCENARIO-JSON
    printf '%s\n' "$1" > "$SCEN"; : > "$FAKE_LOG"; rm -f "$FAKE_PORT_FILE"
    [[ -n "$FAKE_PID" ]] && { kill "$FAKE_PID" 2>/dev/null; wait "$FAKE_PID" 2>/dev/null || true; }
    node "$FAKE" "$SCEN" "$FAKE_LOG" "$FAKE_PORT_FILE" & FAKE_PID=$!
    for _ in $(seq 1 50); do [[ -s "$FAKE_PORT_FILE" ]] && break; sleep 0.1; done
    [[ -s "$FAKE_PORT_FILE" ]] || fail "fake T3 server did not start"
    FAKE_URL="http://127.0.0.1:$(cat "$FAKE_PORT_FILE")"
}
fake_kill() { env T3_WS_URL="$FAKE_URL" T3CODE_HOME="$WORK/t3home-empty" "$SB4/bin/fleet-ctl.sh" kill t3code:thread-fake-1; }
fake_state() { env T3_WS_URL="$FAKE_URL" T3CODE_HOME="$WORK/t3home-empty" "$SB4/bin/fleet-ctl.sh" state t3code:thread-fake-1; }
CAPS='{"threadStop":true,"threadForceStop":true}'
SUBAGENT='"pendingBackgroundTasks":[{"taskId":"review","kind":"subagent"}]'

start_fake "{\"caps\":$CAPS,\"before\":$(fake_thread "$SUBAGENT"),\"afterStop\":{\"pendingBackgroundTasks\":[]}}"
[[ "$(fake_state)" == "working" ]] || fail "fake: completed + running subagent did not read working before kill"
fake_kill || fail "kill of a completed thread with a running subagent failed"
[[ "$(tr '\n' ' ' < "$FAKE_LOG")" == "thread.stop thread.archive " ]] \
    || fail "kill with a running subagent sent [$(tr '\n' ' ' < "$FAKE_LOG")], expected thread.stop then thread.archive"
[[ "$(fake_state)" == "dead" ]] || fail "state after kill is not dead"
ok "completed + running subagent: kill sends thread.stop BEFORE thread.archive (no force needed), then dead"
: > "$FAKE_LOG"
fake_kill || fail "second kill (archived thread) failed"
if grep -q 'thread.archive' "$FAKE_LOG"; then fail "second kill archived again"; fi
ok "second kill -> exit 0, no second archive"

start_fake "{\"caps\":$CAPS,\"before\":$(fake_thread "")}"
fake_kill || fail "kill of a plain completed thread failed"
[[ "$(tr '\n' ' ' < "$FAKE_LOG")" == "thread.stop thread.archive " ]] \
    || fail "plain completed kill sent [$(tr '\n' ' ' < "$FAKE_LOG")]"
ok "plain completed thread: kill exits 0 (thread.stop is always sent, then archive)"

start_fake "{\"caps\":$CAPS,\"before\":$(fake_thread "$SUBAGENT"),\"afterStop\":{},\"afterForce\":{\"pendingBackgroundTasks\":[]}}"
fake_kill || fail "kill with background work that ignores stop failed"
[[ "$(tr '\n' ' ' < "$FAKE_LOG")" == "thread.stop forceStopThread thread.archive " ]] \
    || fail "ignored stop sent [$(tr '\n' ' ' < "$FAKE_LOG")], expected stop, forceStopThread, archive"
ok "background work still live after the 10 s grace -> forceStopThread, then archive"

start_fake "{\"caps\":{},\"before\":$(fake_thread "\"status\":\"running\",\"activeRunId\":\"run-1\""),\"afterStop\":{\"status\":\"interrupted\",\"activeRunId\":null}}"
fake_kill || fail "kill on a server without threadStop failed"
[[ "$(tr '\n' ' ' < "$FAKE_LOG")" == "run.interrupt thread.archive " ]] \
    || fail "no-threadStop kill sent [$(tr '\n' ' ' < "$FAKE_LOG")]"
ok "server without threadStop: run.interrupt on the active run, then archive"
kill "$FAKE_PID" 2>/dev/null; wait "$FAKE_PID" 2>/dev/null || true; FAKE_PID=""

echo "SELFTEST PASS: $PASSES checks — fleet driver seam (mock backend) verified" >&2
