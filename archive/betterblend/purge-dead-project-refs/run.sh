#!/usr/bin/env bash
# Worker launch — betterblend/purge-dead-project-refs (T3, Opus).
# Tier-A repo: --permission-mode auto, NEVER bypassPermissions. The repo's
# committed .claude/settings.json is the allowlist; anything outside it goes
# to the classifier and stalls as a needs-input event rather than proceeding.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
exec claude --permission-mode auto --model opus "$(cat .agent/SPEC.md)"
