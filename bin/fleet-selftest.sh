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
# fleet-ctl cannot spawn; unsupported exit code.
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

cleanup() {
    if [[ "$KEEP" != "--keep" ]]; then rm -rf "$WORK"; else echo "kept: $WORK" >&2; fi
}
trap cleanup EXIT

# Never pick up a real token from the keychain via t3/t3.env, and never let
# the caller's environment choose a backend.
export T3CODE_THREADS_TOKEN=selftest-dummy-not-a-token
unset FLEET_BACKEND FLEET_CONTROL_PLANE FLEET_DRIVER_CALLER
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
REPO="$WORK/scratch-repo"
mkdir -p "$REPO"
git -C "$REPO" init -q -b main
echo "# scratch" > "$REPO/README.md"
git -C "$REPO" add . && git -C "$REPO" -c user.email=selftest@local -c user.name=selftest commit -qm init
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

echo "SELFTEST PASS: $PASSES checks — fleet driver seam (mock backend) verified" >&2
