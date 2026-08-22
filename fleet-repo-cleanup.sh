#!/usr/bin/env bash
# fleet-repo-cleanup.sh
# Restructures the fleet repo: promotes phase2-kit contents to root,
# dedupes orchestrator docs, archives phase1, creates patches/.
#
# Usage:
#   ./fleet-repo-cleanup.sh          # dry run (default) — prints what it would do
#   ./fleet-repo-cleanup.sh --apply  # actually do it
#
# Run from the fleet repo root. Requires clean git status.

set -euo pipefail

APPLY=false
[[ "${1:-}" == "--apply" ]] && APPLY=true

# ---------- helpers ----------
run() {
  if $APPLY; then
    echo "+ $*"
    "$@"
  else
    echo "[dry-run] $*"
  fi
}

fail() { echo "ABORT: $*" >&2; exit 1; }

# ---------- preflight ----------
[[ -d .git ]] || fail "run this from the fleet repo root (no .git here)"
[[ -d phase2-kit ]] || fail "no phase2-kit/ found — wrong directory?"

if $APPLY && [[ -n "$(git status --porcelain)" ]]; then
  fail "working tree not clean — commit or stash first so this lands as one clean commit"
fi

echo "=== Mode: $($APPLY && echo APPLY || echo DRY RUN) ==="
echo

# ---------- 1. dedupe check: linear-intake.md (3 copies) ----------
echo "--- 1. linear-intake.md dedupe ---"
CANON="orchestrator/linear-intake.md"
COPIES=("phase2-kit/linear-intake.md" "phase2-kit/orchestrator/linear-intake.md")

for c in "${COPIES[@]}"; do
  if [[ -f "$c" ]]; then
    if diff -q "$CANON" "$c" >/dev/null 2>&1; then
      echo "  $c is identical to canonical — safe to remove"
      run git rm -q "$c"
    else
      echo "  !! $c DIFFERS from $CANON — review before deleting:"
      echo "     diff \"$CANON\" \"$c\""
      if $APPLY; then
        fail "resolve the drift in $c first (merge wanted changes into $CANON), then rerun"
      fi
    fi
  fi
done

# ---------- 2. dedupe check: orchestrator/CLAUDE.md ----------
echo
echo "--- 2. orchestrator CLAUDE.md dedupe ---"
KIT_CLAUDE="phase2-kit/orchestrator/CLAUDE.md"
if [[ -f "$KIT_CLAUDE" ]]; then
  if diff -q "orchestrator/CLAUDE.md" "$KIT_CLAUDE" >/dev/null 2>&1; then
    echo "  kit copy identical — removing"
    run git rm -q "$KIT_CLAUDE"
  else
    echo "  !! $KIT_CLAUDE DIFFERS from live orchestrator/CLAUDE.md"
    echo "     Live copy is canonical (it's what the Opus session reads)."
    echo "     Review: diff orchestrator/CLAUDE.md $KIT_CLAUDE"
    if $APPLY; then
      fail "resolve CLAUDE.md drift first, then rerun"
    fi
  fi
fi
# remove the now-empty kit orchestrator dir
[[ -d phase2-kit/orchestrator ]] && run bash -c 'rmdir phase2-kit/orchestrator 2>/dev/null || true'

# ---------- 3. delete backup cruft ----------
echo
echo "--- 3. backup files ---"
if [[ -f phase2-kit/bin/dispatch.sh.bak-20260728 ]]; then
  run git rm -q phase2-kit/bin/dispatch.sh.bak-20260728
fi

# ---------- 4. promote phase2-kit contents to root ----------
echo
echo "--- 4. promote kit contents to root ---"

# bin/
if [[ -d phase2-kit/bin ]]; then
  [[ -d bin ]] || run mkdir -p bin
  for f in phase2-kit/bin/*; do
    [[ -f "$f" ]] || continue
    base="$(basename "$f")"
    if [[ -e "bin/$base" ]]; then
      echo "  !! bin/$base already exists at root — resolve manually"
      $APPLY && fail "collision on bin/$base"
    else
      run git mv "$f" "bin/$base"
    fi
  done
fi

# ci/
if [[ -d phase2-kit/ci ]]; then
  if [[ -e ci ]]; then
    echo "  !! ci/ already exists at root — resolve manually"
    $APPLY && fail "collision on ci/"
  else
    run git mv phase2-kit/ci ci
  fi
fi

# skills/
if [[ -d phase2-kit/skills ]]; then
  if [[ -e skills ]]; then
    echo "  !! skills/ already exists at root — resolve manually"
    $APPLY && fail "collision on skills/"
  else
    run git mv phase2-kit/skills skills
  fi
fi

# loose config files
for f in codex-audit.schema.json worker-permissions.settings.json; do
  if [[ -f "phase2-kit/$f" ]]; then
    if [[ -e "$f" ]]; then
      echo "  !! $f already exists at root — resolve manually"
      $APPLY && fail "collision on $f"
    else
      run git mv "phase2-kit/$f" "$f"
    fi
  fi
done

# kit README: keep for manual merge into root README, don't overwrite
if [[ -f phase2-kit/README.md ]]; then
  run git mv phase2-kit/README.md README-phase2-kit-TO-MERGE.md
  echo "  NOTE: merge README-phase2-kit-TO-MERGE.md into README.md by hand, then delete it"
fi

# phase2-kit should now be empty
run bash -c 'rmdir phase2-kit 2>/dev/null || { echo "  !! phase2-kit not empty after moves:"; ls -la phase2-kit; }'

# ---------- 5. phase1-kit: templates stay useful, bootstrap doc archives ----------
echo
echo "--- 5. phase1-kit ---"
[[ -d archive ]] || run mkdir -p archive
if [[ -d phase1-kit ]]; then
  run mkdir -p templates
  [[ -f phase1-kit/AGENTS.md.template ]] && run git mv phase1-kit/AGENTS.md.template templates/AGENTS.md.template
  [[ -f phase1-kit/gates.sh.template ]]  && run git mv phase1-kit/gates.sh.template  templates/gates.sh.template
  [[ -f phase1-kit/phase1-bootstrap.md ]] && run git mv phase1-kit/phase1-bootstrap.md archive/phase1-bootstrap.md
  run bash -c 'rmdir phase1-kit 2>/dev/null || { echo "  !! phase1-kit not empty:"; ls -la phase1-kit; }'
fi

# ---------- 6. patches/ ----------
echo
echo "--- 6. patches/ ---"
[[ -d patches ]] || run mkdir -p patches
echo "  Drop in: t3-control-plane-migration.md, t3-probation-checklist.md"
echo "  If pi-orchestrator-port.md lives elsewhere, move it here too."

# ---------- 7. launch-worker.sh check ----------
echo
echo "--- 7. launch-worker.sh ---"
if [[ ! -f bin/launch-worker.sh ]]; then
  echo "  !! bin/launch-worker.sh NOT in this repo."
  echo "     Find it and bring it in:  git mv <path>/launch-worker.sh bin/  (or cp + git add)"
  echo "     The 'only permitted launch path' should be version-controlled next to dispatch/closeout."
fi

# ---------- 8. summary ----------
echo
echo "=== Done ==="
if $APPLY; then
  echo "Review with: git status && git diff --cached --stat"
  echo "Then: git commit -m 'restructure: promote phase2-kit to root, dedupe orchestrator docs, add patches/'"
  echo
  echo "Post-commit follow-ups (manual):"
  echo "  1. Merge README-phase2-kit-TO-MERGE.md into README.md, delete it"
  echo "  2. Grep for stale paths in scripts/docs:"
  echo "       grep -rn 'phase2-kit\\|phase1-kit' --include='*.sh' --include='*.md' --include='*.json' --include='*.yml' ."
  echo "  3. Update orchestrator/CLAUDE.md if it references kit paths"
  echo "  4. Check claude-hooks-settings.json and agent-ci.yml for hardcoded phase2-kit/bin paths"
else
  echo "Dry run complete. Rerun with --apply to execute."
fi
