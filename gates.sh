#!/usr/bin/env bash
#
# gates.sh — deterministic quality gates for the agent-workflow kit itself.
# Syntax over every script in bin/ and drivers/, the WS client, shellcheck
# when installed, then the fleet driver self-test (mock backend only — it
# never launches a real worker) and the Lysten HQ self-test.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

SCRIPTS=(bin/*.sh drivers/*.sh hq/selftest.sh gates.sh)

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

# Lysten HQ (LYS-805): synthetic ledger, mock driver, and a private Rex server
# it starts and stops itself; the Rex part is skipped, and says so, on a
# machine with no Rex CLI.
echo "== python3 compile hq/*.py"
python3 -I -c 'import sys
for f in sys.argv[1:]:
    compile(open(f, encoding="utf-8").read(), f, "exec")' hq/*.py
echo "== hq/selftest.sh"
hq/selftest.sh

echo "gates: PASS"
