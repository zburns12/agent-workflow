#!/usr/bin/env bash
#
# t3-smoke.sh — Phase 0 smoke test: pinned t3 server + direct WS client
# (t3/ws-client.mjs), thread creation against a scratch repo. Zero provider
# cost: thread.create starts no turn, so no provider CLI ever runs.
#
# Transport note (§2.1 decision gate, answered at Phase 0): the t3code-threads
# shim v0.2.0 is broken against t3@0.0.33 — its auth bootstrap POSTs
# /api/auth/ws-token, which was renamed to /api/auth/websocket-ticket upstream
# (and the WS query param wsToken -> wsTicket). Every shim command fails before
# reaching the server API. The direct WS client is the transport; step 4 below
# records the shim's failure so a future shim release can be re-evaluated.
#
# Everything (server state, scratch repo) lives under a temp dir and is torn
# down on exit. Runs on 127.0.0.1:${SMOKE_PORT} so it never touches a real T3
# instance (the desktop app owns 3773).
#
# Usage: t3-smoke.sh [--keep]   # --keep skips teardown for inspection

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../t3/t3.env
source "$KIT_ROOT/t3/t3.env"
WS_CLIENT="$KIT_ROOT/t3/ws-client.mjs"

SMOKE_PORT="${SMOKE_PORT:-3774}"
KEEP="${1:-}"
WORK="$(mktemp -d /tmp/t3-smoke.XXXXXX)"
SERVER_PID=""

fail() { echo "SMOKE FAIL: $*" >&2; exit 1; }

cleanup() {
    [[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null || true
    if [[ "$KEEP" != "--keep" ]]; then rm -rf "$WORK"; else echo "kept: $WORK" >&2; fi
}
trap cleanup EXIT

echo "== 1. scratch repo" >&2
SCRATCH_REPO="$WORK/scratch-repo"
mkdir -p "$SCRATCH_REPO"
git -C "$SCRATCH_REPO" init -q -b main
echo "# scratch" > "$SCRATCH_REPO/README.md"
git -C "$SCRATCH_REPO" add . && git -C "$SCRATCH_REPO" -c user.email=smoke@local -c user.name=smoke commit -qm init

echo "== 2. pinned server t3@${T3_VERSION} on 127.0.0.1:${SMOKE_PORT}" >&2
SMOKE_HOME="$WORK/t3-home"
mkdir -p "$SMOKE_HOME"
npx -y "t3@${T3_VERSION}" serve \
    --host 127.0.0.1 --port "$SMOKE_PORT" \
    --base-dir "$SMOKE_HOME" --no-browser \
    > "$WORK/server.log" 2>&1 &
SERVER_PID=$!

# Readiness: probe an API route, not "/" — the SPA catch-all answers 200 on
# every GET path before the API router is mounted (learned the hard way).
for i in $(seq 1 90); do
    STATUS=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${SMOKE_PORT}/api/auth/session" 2>/dev/null || echo 000)
    [[ "$STATUS" == "200" ]] && break
    kill -0 "$SERVER_PID" 2>/dev/null || { tail -20 "$WORK/server.log" >&2; fail "server exited early"; }
    sleep 1
    [[ $i == 90 ]] && { tail -20 "$WORK/server.log" >&2; fail "API not ready after 90s"; }
done
echo "   server up (pid $SERVER_PID)" >&2

echo "== 3. bearer token (auth session issue)" >&2
TOKEN="$(npx -y "t3@${T3_VERSION}" auth session issue --base-dir "$SMOKE_HOME" --token-only 2>"$WORK/auth.log")" \
    || { cat "$WORK/auth.log" >&2; fail "could not mint bearer token"; }
[[ -n "$TOKEN" ]] || fail "empty bearer token"
export T3CODE_THREADS_TOKEN="$TOKEN"
export T3_WS_URL="http://127.0.0.1:${SMOKE_PORT}"

echo "== 4. shim status (expected broken at pin $T3_SHIM_TAG — recording)" >&2
if [[ -x "$T3_SHIM_BIN" ]]; then
    SHIM_CONFIG="$WORK/shim-config.json"
    printf '{"servers":{"smoke":{"httpUrl":"%s","bearerTokenEnv":"T3CODE_THREADS_TOKEN"}}}\n' "$T3_WS_URL" > "$SHIM_CONFIG"
    if "$T3_SHIM_BIN" --config "$SHIM_CONFIG" servers ping >/dev/null 2>&1; then
        echo "   NOTE: shim ping PASSES — re-evaluate shim as transport (§2.1)" >&2
    else
        echo "   shim ping fails as expected (ws-token contract drift)" >&2
    fi
else
    echo "   shim not installed; skipping" >&2
fi

echo "== 5. direct WS: probe" >&2
node "$WS_CLIENT" probe > "$WORK/probe.json" || fail "probe failed"

echo "== 6. direct WS: ensure-project + thread.create (no turn, zero cost)" >&2
PROJ_JSON="$(node "$WS_CLIENT" ensure-project --cwd "$SCRATCH_REPO" --title smoke-scratch)" || fail "ensure-project failed"
PROJECT_ID="$(echo "$PROJ_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["projectId"])')"
THREAD_JSON="$(node "$WS_CLIENT" create-thread \
    --project-id "$PROJECT_ID" --title phase0-smoke \
    --instance claude-code --model claude-sonnet-4-6 \
    --branch agent/smoke-test --worktree-path "$WORK/scratch-wt")" || fail "create-thread failed"
THREAD_ID="$(echo "$THREAD_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["threadId"])')"

echo "== 7. read back via shell snapshot" >&2
node "$WS_CLIENT" snapshot | python3 -c "
import json, sys
snap = json.load(sys.stdin)
threads = [t for t in snap.get('threads', []) if t.get('title') == 'phase0-smoke']
assert threads, 'created thread not in snapshot'
t = threads[0]
assert t.get('branch') == 'agent/smoke-test', f\"branch mismatch: {t.get('branch')}\"
assert t.get('worktreePath'), 'worktreePath not persisted'
print(f\"   thread ok: branch={t['branch']} worktreePath={t['worktreePath']}\")
" >&2 || fail "snapshot verification failed"

echo "SMOKE PASS: t3@${T3_VERSION} + direct WS client — project + thread ($THREAD_ID) verified" >&2
