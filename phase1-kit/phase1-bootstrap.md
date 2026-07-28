# Phase 1 Bootstrap — one-shot task spec for Claude Code

<!--
  Usage: open Claude Code at a repo root and paste everything below the
  line into the prompt (or run: claude "$(cat phase1-bootstrap.md)").
  Repeat per active repo. Fill in the TIER before pasting.
-->

---

Apply the "Phase 1" standardization to this repository. Complete this in a
single pass. Do not ask clarifying questions — make conservative judgment
calls and flag anything uncertain in your final summary.

This repo's tier is: [A | B | C]  ← set this before running

## Steps

1. **Write AGENTS.md at the repo root** using the template at
   `~/code/agent-workflow/phase1-kit/AGENTS.md.template` as the structure.
   Fill every section with REAL content by reading this codebase: actual
   directory purposes, actual commands from package.json/Makefile/etc.,
   actual canonical example files for the 1–3 most common task types in
   this repo, and real "What NOT to Do" constraints you can infer from the
   code (generated dirs, logging conventions, import styles). Set the Repo
   Tier line to the tier given above.

   If a CLAUDE.md already exists with real content: migrate its content
   into AGENTS.md first (do not lose anything), then delete the old file.

2. **Symlink CLAUDE.md → AGENTS.md** (`ln -s AGENTS.md CLAUDE.md`).
   Verify the symlink resolves.

3. **Create ./gates.sh** from the template at
   `~/code/agent-workflow/phase1-kit/gates.sh.template`, filling LINT_CMD,
   TYPECHECK_CMD, and TEST_CMD with this repo's real commands (empty string
   for any that don't exist here). `chmod +x gates.sh`. Run it once and
   report the result — if gates fail on the current main branch, do NOT fix
   the failures, just report them.

4. **Delete minion.sh** if a file by that name exists anywhere in this repo.

5. **Commit** everything on a branch named `chore/phase1-agent-standard`
   with a conventional commit message. Do not merge.

## Definition of done

AGENTS.md exists with no unfilled placeholder brackets, CLAUDE.md is a
symlink to it, gates.sh is executable and configured, and the branch is
committed. Your final summary must state: the tier, the gate commands you
configured, the result of the gates.sh trial run, and anything you were
unsure about.
