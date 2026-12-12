#!/usr/bin/env bash
#
# hq.sh — Lysten HQ, the Rex command center (LYS-804, R1 = LYS-805).
# A read-only view of the fleet and a way to jump to an existing worker
# session. It never dispatches, prompts, retries, kills, takes over, merges
# or approves; it writes nothing to the task ledger. Docs: hq/README.md.
#
#   hq.sh open [--adopt]    create what is missing of the HQ layout (idempotent)
#   hq.sh monitor [--once]  live fleet monitor
#   hq.sh pick              choose a worker, focus its existing session
#   hq.sh goto <task>       the same, by client/slug
#   hq.sh home [--open]     return to the HQ session (--open: open it first if it is not)
#   hq.sh status [--json]   one read-only snapshot
#   hq.sh doctor            read-only dependency check

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v python3 >/dev/null 2>&1 || { echo "error: hq: python3 is required (it is already a kit dependency)" >&2; exit 2; }
exec python3 -B "$KIT_ROOT/hq/hq.py" "$@"
