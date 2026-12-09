#!/usr/bin/env bash
#
# gates.sh — deterministic quality gates for the agent-workflow kit itself.
# Syntax over every script in bin/ and drivers/, the WS client, shellcheck
# when installed, then the fleet driver self-test (mock backend only — it
# never launches a real worker).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

SCRIPTS=(bin/*.sh drivers/*.sh gates.sh)

echo "== bash -n"
for f in "${SCRIPTS[@]}"; do
    bash -n "$f" || { echo "gates: bash -n failed: $f" >&2; exit 1; }
done
echo "   ${#SCRIPTS[@]} scripts ok"

echo "== node --check t3/ws-client.mjs"
node --check t3/ws-client.mjs

echo "== shellcheck"
if command -v shellcheck >/dev/null 2>&1; then
    # Error severity only (LYS-801 tracks clearing the warning/info/style
    # findings; until then a stricter gate would fail on main itself).
    shellcheck -x -S error "${SCRIPTS[@]}"
    echo "   ok (error severity only)"
else
    echo "   skipped: shellcheck not installed (brew install shellcheck)"
fi

echo "== bin/fleet-selftest.sh"
bin/fleet-selftest.sh

echo "gates: PASS"
