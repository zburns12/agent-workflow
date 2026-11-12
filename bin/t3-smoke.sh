#!/usr/bin/env bash
#
# t3-smoke.sh — pinned t3 server + direct WS client (t3/ws-client.mjs) +
# drivers/t3code.sh, end to end against a SCRATCH server and scratch repo.
# Zero provider cost and no real worker, by construction:
#
#   - the server runs on 127.0.0.1:${SMOKE_PORT} (never 3773) with a temp
#     base-dir AND a temp T3CODE_HOME, so the npm launcher installs its runtime
#     there too — nothing under ~/.t3 is read or written;
#   - its settings.json is seeded BEFORE start: the real provider instances
#     (claudeAgent, codex) are DISABLED, and the only enabled instance,
#     `fleetsmoke`, is a claudeAgent driver whose binary path does not exist.
#     A 0.1.8 server otherwise auto-detects the local claude/codex CLIs and a
#     launched turn would run a real agent. Step 4 asserts this before any
#     launch; a launched run therefore stalls or fails at the provider layer;
#   - the token is minted against the temp base-dir; t3/t3.env is sourced with
#     a placeholder token set, so it never reads the keychain.
#
# Covers: handshake (ticket + orchestrationProtocol) via probe, server version
# == pin, ensure-project (create + idempotent), thread.create readback,
# launchThread with a worktree strategy cut from origin (worktree reported,
# real, on the branch, at origin/main), and through bin/fleet-ctl.sh: state,
# output, prompt, kill (+ idempotent, worktree kept), state of an unknown
# thread; then bin/launch-worker.sh FLEET_BACKEND=t3code against the scratch
# server (refused at the provider-instance check — real instances are
# disabled — with SP-7 triage) and the version-drift warning (sandbox kit
# with a different pin).
# What it cannot cover (no real provider): a completed run (`done`), an
# approval/user-input request (`blocked`), real model pass-through. Those are
# verified live by the orchestrator.
#
# Usage: t3-smoke.sh [--keep]   # --keep skips teardown for inspection

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Placeholder so t3/t3.env never falls through to the keychain; replaced by the
# scratch token in step 3.
export T3CODE_THREADS_TOKEN="${T3CODE_THREADS_TOKEN:-smoke-placeholder-not-a-token}"
# shellcheck source=../t3/t3.env
source "$KIT_ROOT/t3/t3.env"
WS_CLIENT="$KIT_ROOT/t3/ws-client.mjs"
CTL="$KIT_ROOT/bin/fleet-ctl.sh"
# shellcheck source=../drivers/_contract.sh
source "$KIT_ROOT/drivers/_contract.sh"

SMOKE_PORT="${SMOKE_PORT:-3774}"
# Canonical decimal only (no leading zero, digits only), then compared
# numerically: `03773` must not slip past as "not 3773".
fleet_valid_port "$SMOKE_PORT" || { echo "SMOKE FAIL: SMOKE_PORT must be a decimal port 1-65535 without leading zeros (got '$SMOKE_PORT')" >&2; exit 1; }
fleet_valid_port "$T3_PORT" || { echo "SMOKE FAIL: T3_PORT in t3/t3.env is not a valid port ('$T3_PORT')" >&2; exit 1; }
if (( 10#$SMOKE_PORT == 3773 || 10#$SMOKE_PORT == 10#$T3_PORT )); then
    echo "SMOKE FAIL: refusing to use the live port $SMOKE_PORT" >&2; exit 1
fi
KEEP="${1:-}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/t3-smoke.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
SERVER_PID=""
PASSES=0

fail() { echo "SMOKE FAIL: $*" >&2; exit 1; }
ok()   { PASSES=$((PASSES + 1)); echo "   ok: $*" >&2; }
jget() { python3 -c 'import json,sys; v=json.loads(sys.argv[1]).get(sys.argv[2]); print("" if v is None else ("true" if v is True else "false" if v is False else v))' "$1" "$2"; }

cleanup() {
    if [[ -n "$SERVER_PID" ]]; then
        pkill -P "$SERVER_PID" 2>/dev/null || true
        kill "$SERVER_PID" 2>/dev/null || true
        # The launcher forwards SIGTERM to the server binary and exits with it:
        # wait (bounded) so no scratch server outlives the script.
        for _ in $(seq 1 20); do
            kill -0 "$SERVER_PID" 2>/dev/null || break
            sleep 0.5
        done
        lsof -nP -iTCP:"$SMOKE_PORT" -sTCP:LISTEN >/dev/null 2>&1 \
            && echo "warn: something still listens on scratch port $SMOKE_PORT after teardown" >&2
    fi
    if [[ "$KEEP" != "--keep" ]]; then rm -rf "$WORK"; else echo "kept: $WORK" >&2; fi
}
trap cleanup EXIT

# Same isolation as the drivers: git -C must mean the scratch repo.
isolate_git
unset FLEET_BACKEND FLEET_CONTROL_PLANE FLEET_DRIVER_CALLER

echo "== 1. scratch repo with a bare origin" >&2
ORIGIN="$WORK/origin.git"
SCRATCH_REPO="$WORK/scratch-repo"
git init -q --bare -b main "$ORIGIN"
mkdir -p "$SCRATCH_REPO"
git -C "$SCRATCH_REPO" init -q -b main
echo "# scratch" > "$SCRATCH_REPO/README.md"
git -C "$SCRATCH_REPO" add .
git -C "$SCRATCH_REPO" -c user.email=smoke@local -c user.name=smoke commit -qm init
git -C "$SCRATCH_REPO" remote add origin "$ORIGIN"
git -C "$SCRATCH_REPO" push -q origin main
git -C "$SCRATCH_REPO" remote set-head origin main
ORIGIN_SHA="$(git -C "$SCRATCH_REPO" rev-parse origin/main)"
ok "scratch repo at $SCRATCH_REPO, origin/main @ ${ORIGIN_SHA:0:7}"

echo "== 2. pinned server t3@${T3_VERSION} on 127.0.0.1:${SMOKE_PORT}" >&2
SMOKE_HOME="$WORK/t3-home"
mkdir -p "$SMOKE_HOME/userdata"
cat > "$SMOKE_HOME/userdata/settings.json" <<'EOF'
{"providerInstances": {
  "claudeAgent": {"driver": "claudeAgent", "enabled": false},
  "codex":       {"driver": "codex", "enabled": false},
  "fleetsmoke":  {"driver": "claudeAgent", "enabled": true,
                  "config": {"binaryPath": "/nonexistent/fleet-smoke-no-provider"}}
}}
EOF
export T3CODE_HOME="$SMOKE_HOME"
npx -y "t3@${T3_VERSION}" serve \
    --host 127.0.0.1 --port "$SMOKE_PORT" \
    --base-dir "$SMOKE_HOME" --no-browser \
    > "$WORK/server.log" 2>&1 &
SERVER_PID=$!

# Readiness: probe an API route, not "/" — the SPA catch-all answers 200 on
# every GET path before the API router is mounted (learned the hard way).
# First run downloads the server runtime into the temp T3CODE_HOME.
for i in $(seq 1 240); do
    STATUS=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${SMOKE_PORT}/api/auth/session" 2>/dev/null || echo 000)
    [[ "$STATUS" == "200" ]] && break
    kill -0 "$SERVER_PID" 2>/dev/null || { tail -20 "$WORK/server.log" >&2; fail "server exited early"; }
    sleep 1
    [[ $i == 240 ]] && { tail -20 "$WORK/server.log" >&2; fail "API not ready after 240s"; }
done
ok "server up (pid $SERVER_PID)"

echo "== 3. bearer token (auth session issue, scratch base-dir)" >&2
TOKEN="$(npx -y "t3@${T3_VERSION}" auth session issue --base-dir "$SMOKE_HOME" --token-only 2>"$WORK/auth.log")" \
    || { cat "$WORK/auth.log" >&2; fail "could not mint bearer token"; }
[[ -n "$TOKEN" ]] || fail "empty bearer token"
export T3CODE_THREADS_TOKEN="$TOKEN"
export T3_WS_URL="http://127.0.0.1:${SMOKE_PORT}"
ok "token minted (not printed)"

echo "== 4. probe: handshake, version, provider-less guarantee" >&2
PROBE="$(node "$WS_CLIENT" probe)" || fail "probe failed"
[[ "$(jget "$PROBE" serverVersion)" == "$T3_VERSION" ]] || fail "server reports $(jget "$PROBE" serverVersion), pin is $T3_VERSION"
ok "handshake + server.getConfig; serverVersion == pin ($T3_VERSION), protocol $(jget "$PROBE" orchestrationProtocolVersion)"
python3 -c '
import json, sys
provs = {p["instanceId"]: p for p in json.loads(sys.argv[1])["config"].get("providers", [])}
enabled = sorted(i for i, p in provs.items() if p.get("enabled"))
assert enabled == ["fleetsmoke"], "enabled provider instances must be exactly [fleetsmoke], got %r" % enabled
assert provs["fleetsmoke"].get("status") != "ready", "fleetsmoke must not be runnable, status=%r" % provs["fleetsmoke"].get("status")
' "$PROBE" || fail "scratch server is NOT provider-less — refusing to launch anything"
ok "only enabled instance is fleetsmoke (not runnable); claudeAgent/codex disabled"

echo "== 5. ensure-project (create, then idempotent)" >&2
P1="$(node "$WS_CLIENT" ensure-project --cwd "$SCRATCH_REPO" --title smoke-scratch)" || fail "ensure-project failed"
P2="$(node "$WS_CLIENT" ensure-project --cwd "$SCRATCH_REPO" --title smoke-scratch)" || fail "ensure-project (2nd) failed"
PROJECT_ID="$(jget "$P1" projectId)"
[[ "$(jget "$P1" created)" == "true" && "$(jget "$P2" created)" == "false" && "$(jget "$P2" projectId)" == "$PROJECT_ID" ]] \
    || fail "ensure-project not idempotent: $P1 / $P2"
ok "project $PROJECT_ID created once, found the second time"

echo "== 6. thread.create (no run) + snapshot readback" >&2
THREAD_JSON="$(node "$WS_CLIENT" create-thread \
    --project-id "$PROJECT_ID" --title smoke-create \
    --instance fleetsmoke --model smoke-model \
    --branch agent/smoke-create --worktree-path "$WORK/create-wt")" || fail "create-thread failed"
CREATED_ID="$(jget "$THREAD_JSON" threadId)"
node "$WS_CLIENT" snapshot | python3 -c "
import json, sys
snap = json.load(sys.stdin)
t = [t for t in snap.get('threads', []) if t.get('id') == '$CREATED_ID']
assert t, 'created thread not in snapshot'
t = t[0]
assert t.get('branch') == 'agent/smoke-create', 'branch mismatch: %r' % t.get('branch')
assert t.get('worktreePath'), 'worktreePath not persisted'
assert t.get('status') == 'idle', 'fresh thread status %r, expected idle' % t.get('status')
" || fail "snapshot verification failed"
ok "thread $CREATED_ID: branch + worktreePath persisted, status idle"
[[ "$("$CTL" state "t3code:$CREATED_ID")" == "working" ]] || fail "idle thread did not map to working"
ok "fleet-ctl state on an idle thread -> working"

echo "== 7. launchThread: worktree strategy from origin + first message" >&2
SPEC="$WORK/spec.md"
printf '# smoke spec\nSMOKE-SPEC-MARKER-41c2\n' > "$SPEC"
LAUNCH="$(node "$WS_CLIENT" start-turn --cwd "$SCRATCH_REPO" --title smoke/launch \
    --instance fleetsmoke --model smoke-model --runtime-mode auto \
    --branch agent/smoke-launch --base-branch main --start-from-origin \
    --spec-file "$SPEC")" || fail "start-turn failed"
echo "$LAUNCH" | sed 's/^/   | /' >&2
THREAD_ID="$(jget "$LAUNCH" threadId)"
WT="$(jget "$LAUNCH" worktreePath)"
HANDLE="t3code:$THREAD_ID"
[[ -n "$WT" && -d "$WT" ]] || fail "worktree not reported or missing: '$WT'"
[[ "$(git -C "$WT" rev-parse --abbrev-ref HEAD)" == "agent/smoke-launch" ]] || fail "worktree not on agent/smoke-launch"
[[ "$(git -C "$WT" rev-parse HEAD)" == "$ORIGIN_SHA" ]] || fail "worktree not cut at origin/main"
[[ "$WT" != "$SCRATCH_REPO" ]] || fail "thread runs in the project root, not a worktree (P-4)"
ok "worktree $WT reported, real, on agent/smoke-launch at origin/main"

echo "== 8. fleet-ctl state / prompt / output / kill on $HANDLE" >&2
STATE="$("$CTL" state "$HANDLE")" || fail "state exited non-zero"
[[ "$STATE" == "working" || "$STATE" == "dead" ]] || fail "launched thread state '$STATE' (expected working, or dead if the provider failure already landed)"
ok "state -> $STATE (no real provider: run stalls or fails; never done/blocked)"
"$CTL" prompt "$HANDLE" "smoke follow-up SMOKE-PROMPT-MARKER-9d1e" || fail "prompt failed"
ok "prompt delivered (message.dispatch with the thread's model selection)"
OUTPUT="$("$CTL" output "$HANDLE")" || fail "output failed"
grep -q 'SMOKE-SPEC-MARKER-41c2' <<<"$OUTPUT" || fail "output lacks the spec: $OUTPUT"
grep -q 'SMOKE-PROMPT-MARKER-9d1e' <<<"$OUTPUT" || fail "output lacks the prompt: $OUTPUT"
ok "output shows the spec and the follow-up turn"
"$CTL" kill "$HANDLE" || fail "kill failed"
[[ "$("$CTL" state "$HANDLE")" == "dead" ]] || fail "state after kill is not dead"
"$CTL" kill "$HANDLE" || fail "second kill not idempotent"
[[ -d "$WT" ]] || fail "kill removed the worktree (closeout.sh's job)"
ok "kill -> dead (stopped + archived), idempotent, worktree kept"
rc=0; "$CTL" prompt "$HANDLE" "too late" 2>/dev/null || rc=$?
[[ $rc -eq 1 ]] || fail "prompt to a killed thread -> exit $rc, expected 1"
ok "prompt to a killed thread fails (exit 1)"
[[ "$("$CTL" state "t3code:thread-does-not-exist-0000")" == "dead" ]] || fail "unknown thread did not map to dead"
ok "state of an unknown thread -> dead"

echo "== 9. launch-worker.sh FLEET_BACKEND=t3code against the scratch server" >&2
LW_SPEC="$WORK/lw-spec.md"; printf '# smoke lw spec\n' > "$LW_SPEC"
rc=0
FLEET_BACKEND=t3code "$KIT_ROOT/bin/launch-worker.sh" --client smoke --task-slug lw --tier T3 \
    --spec "$LW_SPEC" --repo "$SCRATCH_REPO" >"$WORK/lw.out" 2>"$WORK/lw.err" || rc=$?
[[ $rc -ne 0 ]] || fail "launch with a disabled tier instance succeeded: $(cat "$WORK/lw.out")"
grep -q 'layer triage: SERVER-layer' "$WORK/lw.err" || fail "no SP-7 triage line: $(cat "$WORK/lw.err")"
grep -q 'is disabled' "$WORK/lw.err" || fail "refusal is not the disabled-instance check: $(cat "$WORK/lw.err")"
! grep -q 'T3 VERSION' "$WORK/lw.err" || fail "drift warning fired with matching versions"
! grep -qF "$TOKEN" "$WORK/lw.err" "$WORK/lw.out" || fail "bearer token leaked into launch output"
ok "launch path reaches the server, refused at the disabled-instance check, SP-7 triage, no drift warning, no token leak"

echo "== 10. version-drift warning (sandbox kit with a different pin)" >&2
SB="$WORK/kit"
mkdir -p "$SB"
cp -R "$KIT_ROOT/bin" "$KIT_ROOT/drivers" "$KIT_ROOT/t3" "$SB/"
sed 's/^T3_VERSION=.*/T3_VERSION=0.0.0-smoke-drift/' "$KIT_ROOT/t3/t3.env" > "$SB/t3/t3.env"
rc=0
FLEET_BACKEND=t3code "$SB/bin/launch-worker.sh" --client smoke --task-slug drift --tier T3 \
    --spec "$LW_SPEC" --repo "$SCRATCH_REPO" >/dev/null 2>"$WORK/drift.err" || rc=$?
grep -q "T3 VERSION DRIFT" "$WORK/drift.err" || fail "no drift warning: $(cat "$WORK/drift.err")"
grep -q "t3@${T3_VERSION}" "$WORK/drift.err" && grep -q "t3@0.0.0-smoke-drift" "$WORK/drift.err" \
    && grep -q "bin/t3-bump.sh" "$WORK/drift.err" || fail "drift warning does not name both versions and t3-bump.sh"
grep -q 'layer triage' "$WORK/drift.err" || fail "drift warning stopped the launch attempt (must only warn)"
ok "drift warning names server + pin + bin/t3-bump.sh and does not refuse"

echo "SMOKE PASS: $PASSES checks — t3@${T3_VERSION} + ws-client + drivers/t3code.sh verified against a provider-less scratch server" >&2
