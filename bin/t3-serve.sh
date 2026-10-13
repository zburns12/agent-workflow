#!/usr/bin/env bash
#
# t3-serve.sh — run the pinned T3 Code server with the §7 security posture,
# and mint credentials for the two client classes.
#
# Usage:
#   t3-serve.sh serve [--local]   # start the server (default: bind Tailscale IP;
#                                 #   --local binds 127.0.0.1 for smoke tests)
#   t3-serve.sh token [--store]   # mint a 30-day bearer token for headless clients
#                                 #   (--store: save to keychain item fleet-t3-token)
#   t3-serve.sh pair              # mint a one-time mobile pairing token (QR)
#
# Posture (patches/t3-control-plane-migration.md §7):
#   - Pinned version from t3/t3.env, never @latest.
#   - Bind Tailscale (or loopback), NEVER 0.0.0.0.
#   - Orchestrator dispatch uses this endpoint; T3 Connect is mobile-only.

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../t3/t3.env
source "$KIT_ROOT/t3/t3.env"
export T3CODE_HOME

resolve_host() {
    if [[ "${1:-}" == "--local" ]]; then
        echo "127.0.0.1"; return
    fi
    local ts_ip
    ts_ip="$(tailscale ip -4 2>/dev/null | head -1 || true)"
    if [[ -z "$ts_ip" ]]; then
        echo "error: no Tailscale IPv4 (is tailscaled up?). Use '--local' for a loopback smoke run; 0.0.0.0 is never acceptable (§7.1)." >&2
        exit 1
    fi
    echo "$ts_ip"
}

CMD="${1:-serve}"
case "$CMD" in
    serve)
        HOST="$(resolve_host "${2:-}")"
        echo "t3@${T3_VERSION} serve on ${HOST}:${T3_PORT} (state: ${T3CODE_HOME})" >&2
        exec npx -y "t3@${T3_VERSION}" serve \
            --host "$HOST" \
            --port "$T3_PORT" \
            --base-dir "$T3CODE_HOME" \
            --no-browser
        ;;
    token)
        # Scoped bearer for headless clients (launch-worker.sh / ws-client.mjs).
        # Stdout is the token only. With --store, the token goes into the macOS
        # keychain (item fleet-t3-token) where t3/t3.env reads it, and nothing
        # is printed.
        TOKEN="$(npx -y "t3@${T3_VERSION}" auth session issue \
            --base-dir "$T3CODE_HOME" --ttl 30d --label fleet-orchestrator --token-only)"
        [[ -n "$TOKEN" ]] || { echo "error: empty token" >&2; exit 1; }
        if [[ "${2:-}" == "--store" ]]; then
            security add-generic-password -s fleet-t3-token -a "$USER" -w "$TOKEN" -U >/dev/null
            echo "stored: keychain item fleet-t3-token (30-day TTL — re-run before it expires)" >&2
        else
            printf '%s\n' "$TOKEN"
        fi
        ;;
    pair)
        # One-time mobile pairing credential. Pairing links are credentials —
        # treat the output accordingly (§7.1).
        exec npx -y "t3@${T3_VERSION}" pair --base-dir "$T3CODE_HOME"
        ;;
    *)
        echo "usage: t3-serve.sh [serve [--local]|token [--store]|pair]" >&2
        exit 2
        ;;
esac
